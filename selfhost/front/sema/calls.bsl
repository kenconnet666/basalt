//*
调用：直接调和方法、默认值，泛型函数的实例，
lambda、函数当值、调一个值，贴进来的 fn 和回调。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{find_word};
import .hir;
import .query_chain;
import .guesses;
import .padding;
import .regions;
import .types;
import .spelling;
import .from_zig;
import .code_index;

// ---------------------------------------------------------------- 调用：函数、方法（经值的自动取地址）、参数的默认值

// 调用查不下去（找不到函数、模块没读进来）：实参不查了，但里面用到的变量照样算用过（不连带报“没用过”）
fn call_failed(b: *Body, n: *ast.Node, c: ast.Call) *hir.Expr {
    for x in c.args { skip_expr(b, x); }
    return error_expr(b, n.span);
}

// 个数对不上的调用：实参照样各按自己那个参数的类型试查——正在写的调用总是缺几个，里面的名字要着色、要补全
fn skip_args(b: *Body, args: []const *ast.Node, params: []const *Type) void {
    for x, i in args, [0..) {
        mark_used_in(b, x);
        shadow_typed(b, x, if (i < params.len) params[i] else null);
    }
}

pub fn call(b: *Body, n: *ast.Node, c: ast.Call, expected: ?*Type) *hir.Expr {
    const quiet = b.quiet_stale;
    defer b.quiet_stale = quiet;
    b.wants = expected;
    if (c.callee.data is .field f and f.name in .{ "free", "destroy" }) b.quiet_stale = true; // 放掉：不读里面存的
    // LSP 的补全：x.探针(…)——方法、模块的函数的名字后面已经有括号（改一个现成的调用、编辑器先补了括号）。
    // 按取成员探一遍（能写的名字都在那边列），再照常查这个调用
    if (c.callee.data == .field and code_index.probing(b.x.c, c.callee.data.field.name))
        _ = field(b, c.callee, c.callee.data.field, expected);
    if (c.callee.data == .ident and code_index.probing(b.x.c, c.callee.data.ident)) // 探针(…)
        code_index.probe_names(b.ctx(), b, false, expected);
    // SQL 数据源上的子句链（db.from(User).where(|u| => …).select(…)）：拼成查询，照查询翻译（query_chain.bsl）
    // 修饰写在子句中间（db.from(User).where_key(1).select(…)）也收进来
    if (c.callee.data == .field) {
        const nm = c.callee.data.field.name;
        const made = if (is_clause_method(nm) or is_runtime_modifier(nm)) chain_to_query(b, n)
            else if (nm == "count") rewrites(b).get(n)
            else null; // count：分组里带条件的（note_rows）
        if (made) |m| {
            switch (m.data) {
                .query => |q| return query_value(b, m, q),
                .call => |cc| {
                    // 链最外面的修饰（db.from(T).take(1)、….select(…).with_deleted()）：n 记成了“拼成查询的”不登记，
                    // 接回去的这个调用是直接查的——方法名在这里登记（着色、悬停、跳到那个方法）
                    const e = call(b, m, cc, expected);
                    if (b.x.c.w.opts.index != null) index_expr(b, m, e);
                    return e;
                },
                else => return error_expr(b, n.span),
            }
        }
    }
    if (c.args.len != 0 and c.args[^1].data == .lambda) { // 视图的声明：query.view(App, Post, |p| => .{ … })
        if (view_to_query(b, n)) |m| return call(b, m, m.data.call, expected);
    }
    // 写在值的位置上的 RawList(u8)、schema.Object(F, T)：类型构造器造出的类型当值；RawList(u8){}：空的字面量
    if (ctor_symbol(b.ctx(), c.callee)) |cs| {
        const t = instantiate_type(b.ctx(), cs, c.args, n.span);
        if (is_err(t)) return call_failed(b, n, c);
        return type_value(b, t, n.span);
    }
    if (ends_of_text(b, n, c)) |e| return e;
    if (interface_callee(b.ctx(), c.callee)) |it| { // Iter(.{ .Item = u32 })：绑了关联类型的接口当值
        const t = bind_interface(b.ctx(), it, c.args, n.span);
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
            if (bound(b.x, name)) |v| { // 泛型的绑定：编译期的参数是函数的（comptime f: *const fn () T）能调，类型和别的值不能
                if (v.* != .ty) {
                    const f = check(b, c.callee, null);
                    if (callable(f.ty)) return call_value(b, n, f, c.args);
                }
                const what = if (v.* == .ty) "a type: build it with 'T{ … }' or convert with 'x as T'"
                    else "a compile-time value, not a function";
                rep(b, "S011", c.callee.span, $"'{name}' is {what}");
                return call_failed(b, n, c);
            }
            if (b.find_local(name) != null or has_outer(b, name))
                return call_value(b, n, check(b, c.callee, null), c.args); // 调一个值：Fn / *fn
            // 类型里不带 self 的函数先找（类型自己的名字，里层盖住外层）：Math(T) 里的 dot 调的是这个实例的，不是模块里同名的；
            // 带 self 的方法照旧排在模块后面（方法里直接写 close(fd) 是模块里的 C 函数，不是同名的方法 self.close(f)）
            if (type_fn_call(b, n, c, name, false)) |e| return e;
            const s = lookup(b.x.c, name, b.at(c.callee.span));
            if (s == null) {
                if (type_fn_call(b, n, c, name, true)) |e| return e; // 类型里带 self 的方法：在它的方法里直接写名字（参数全写）
                if (name == "type") { // type(x)（Python）
                    rep(
                        b, "S011", c.callee.span,
                        "the type of a value is '#TypeOf(x)' (its name as text: '#type_name(#TypeOf(x))')"
                    );
                    return call_failed(b, n, c);
                }
                if (b.tt().builtin(name) != null) { // u32(x)：内建的类型不能调，转换写 as
                    rep(b, "S011", c.callee.span, $"'{name}' is a type: convert with 'x as {name}'");
                    return call_failed(b, n, c);
                }
                if (names_itself(b, name)) { // const walk = |x| => … walk(…)：类型还没推出来
                    rep(
                        b, "S001", c.callee.span,
                        $"a lambda that calls itself needs its type written: 'const {name}: Fn(…) … = |…| => …' ('void' when it returns nothing)"
                    );
                    return call_failed(b, n, c);
                }
                if (spelling.missing_import(b.x.c, b.at(c.callee.span), name, "function")) return call_failed(b, n, c);
                if (print_elsewhere(b, n, c)) return call_failed(b, n, c); // printf("%d\n", n)
                if (spelling.function_elsewhere(b, n.span, c.callee.span, c.args, name)) return call_failed(b, n, c);
                // Vec(i32).init(a)、Map(K, V).init(a)：别的语言里的容器
                if (spelling.type_elsewhere(b.x.c, b.at(c.callee.span), b.at(n.span), name, c.args))
                    return call_failed(b, n, c);
                if (spelling.another_file(b.x.c, b.at(c.callee.span), name, "function")) return call_failed(b, n, c);
                spelling.rep_like(
                    b, "S001", c.callee.span, $"unknown function '{name}'", name, spelling.of_name(b.x, b, name, false)
                );
                return call_failed(b, n, c);
            }
            if (s.kind == .global) {
                resolve(b.x.c, s);
                return call_value(b, n, check(b, c.callee, null), c.args); // 全局的 *fn / Fn（分派表这类）：调它的值
            }
            if (s.kind == .type) {
                type_called(b, n, c, name);
                return call_failed(b, n, c);
            }
            if (s.kind == .alias) return call_failed(b, n, c); // 指不到的 import：在 import 那里报过了
            if (s.kind != .fn_) { // 模块、import 进来的名字这些
                rep(b, "S011", c.callee.span, $"'{name}' isn't a function");
                return call_failed(b, n, c);
            }
            resolve(b.x.c, s);
            if (s.generic) return generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, null);
            const func = s.func ?? return call_failed(b, n, c);
            return call_direct(b, n, func, null, c);
        },
        .field => |f| {
            if (module_named(b.ctx(), f.base)) |m| { // geo.area(…)
                const s = module_member(b.x, m, f.base, f.name, f.name_span, true) ?? {
                    if (!from_zig.zig_call(b, n, c) and !print_elsewhere(b, n, c) and !library_call(b, n, c))
                        _ = module_member(b.x, m, f.base, f.name, f.name_span, false);
                    return call_failed(b, n, c);
                };
                if (s.kind == .type) {
                    type_called(b, n, c, fmt.alloc_print(b.al(), $"{n_text(b, f.base.span)}.{f.name}"));
                    return call_failed(b, n, c);
                }
                if (s.kind != .fn_) {
                    rep(b, "S011", c.callee.span, $"this is not a function, so it can't be called");
                    return call_failed(b, n, c);
                }
                if (s.generic) return generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, null);
                const func = s.func ?? return call_failed(b, n, c);
                return call_direct(b, n, func, null, c);
            }
            const path = n_text(b, c.callee.span); // std.mem.eql(u8, a, b)、fs.cwd().openFile(p, .{})
            if ((path.starts_with("std.") or path.starts_with("fs.cwd()")) and from_zig.zig_call(b, n, c))
                return call_failed(b, n, c);
            if (nowhere(b, c.callee) and (print_elsewhere(b, n, c) or library_call(b, n, c))) // console.log(x)、strconv.Atoi(s)
                return call_failed(b, n, c);
            if (as_type_name(b.ctx(), f.base)) |t| return static_call(b, n, t, f, c);
            if (f.base.data == .istring and c.args.len == 1 and f.name in .{
                "alloc", "dupe", "to_owned", "to_string"
            }) {
                // $"…{x}…".alloc(a)：在 a 里拼一段字
                const new = fmt.alloc_print(
                    b.al(), $"fmt.alloc_print({n_text(b, c.args[0].span)}, {n_text(b, f.base.span)})"
                );
                rep(b, "S012", f.name_span, $"text put together in an allocator is '{new}' (import std.core.fmt)");
                fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
                return mk(b, b.tt().slice(b.tt().u8_t(), false), n.span, .undef); // 照拼好的接着查
            }
            const base = field_base(b, c.callee, f);
            if (is_err(base.ty)) {
                code_index.index_guessed_member(b, f.name_span, base.ty, f.name, .method);
                return call_failed(b, n, c);
            }
            if (base.ty.data == .meta) return static_call(b, n, resolve_type(b.ctx(), f.base), f, c); // f.type.make(…)：值是类型
            if (base.ty.data == .interface_) return iface_method_call(b, n, base.ty, base, f, c); // 经函数表调
            if (base.ty.data == .pointer
                    and !base.ty.data.pointer.many
                    and base.ty.data.pointer.elem.data == .interface_) {
                const iv = base.ty.data.pointer.elem;
                return iface_method_call(b, n, iv, mk_at(b, iv, base.span, .{ .deref = base }), f, c);
            }
            var t = base.ty;
            if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
            const nd0 = t.named();
            if (nd0 != null and nd0.generic_fns.get(f.name) != null) { // 泛型的方法：x 是 self（自动取地址同普通方法）
                const nd = nd0;
                const gf = nd.generic_fns.get(f.name).!;
                if (nd.unit != b.x.c.unit and !gf.is_pub) {
                    not_pub(
                        b, c.callee.span, fmt.alloc_print(b.al(), $"{nd.display}.{f.name}"), nd.unit, gf.name_span, nd,
                        f.name_span
                    );
                    return call_failed(b, n, c);
                }
                const no_self = gf.params.len == 0
                    or (gf.params[0].is_comptime and gf.params[0].name != "self")
                    or is_type_kw(gf.params[0].ty)
                    or has_infer(gf.params[0].ty);
                if (no_self) {
                    rep(
                        b, "S012", c.callee.span,
                        $"'{nd.display}.{f.name}' has no self parameter; call it as '{nd.display}.{f.name}(…)'"
                    );
                    return call_failed(b, n, c);
                }
                const self_t = resolve_type(Ctx.in_type(b.x.c.w, t), gf.params[0].ty);
                const self_arg = self_value(b, base, self_t, t, f.name_span, f.name) ?? return call_failed(b, n, c);
                return generic_call(b, n, gf, nd.unit, t, c, self_arg);
            }
            var found: ?*hir.Function = if (nd0 != null) method_here(b, t, f.name, f.name_span) else null;
            if (found == null) found = default_for(b, t, f.name); // 接口的默认实现（在默认实现里、或者 where 约束了这个类型）
            const seq = as_array(b, f.base, base);
            if (found == null and (nd0 == null or flags_enum(base.ty) or seq != base)) { // 内建的类型（切片、数组、字符串）：std 给它挂的方法，接收者当第一个实参
                if (plain_search(b, t, &f, c.args)) return call_failed(b, n, c);
                if (call_builtin_method(b, n, c, seq, f.base.span, f.name)) |result| return result;
            }
            const func = found;
            if (func == null) {
                if (t.data == .struct_ and t.data.struct_.field_index(f.name) != null)
                    return call_value(b, n, field(b, c.callee, f, null), c.args); // 字段是 Fn / *fn
                if (is_sql_source(b, t)) { // 出口、修饰直接写在数据源上（db.from(User).count()）：数据源当整行的查询
                    if (bare_source_to_query(b, n)) |m| {
                        const e = call(b, m, m.data.call, expected);
                        if (b.x.c.w.opts.index != null) index_expr(b, m, e); // 出口的名字（count、to_list）：接回去的调用是直接查的
                        return e;
                    }
                }
                no_method(b, n, c, f, base, t);
                code_index.index_guessed_member(b, f.name_span, t, f.name, .method);
                return call_failed(b, n, c);
            }
            const sig = func.ty ?? return call_failed(b, n, c);
            if (sig.data.function.params.len == 0) {
                rep(
                    b, "S012", f.name_span,
                    $"'{tname(b, t)}.{f.name}' has no self parameter; call it as '{tname(b, t)}.{f.name}(…)'"
                );
                return call_failed(b, n, c);
            }
            if (f.name == "deinit" or func.releases) { // x.deinit()、@releases 的方法（t.join()）：S106 不管它了
                if (base.data == .local) base.data.local.released = true;
            }
            if (f.name == "detach" and base.data == .local) base.data.local.let_go = true;
            const self_arg = self_value(
                b, base, sig.data.function.params[0], t, f.name_span, f.name
            ) ?? return call_failed(b, n, c);
            return call_direct(b, n, func, self_arg, c);
        },
        .enum_lit => |name| { // .make(…)：声明字面量，期望的类型里的函数（syntax.md 第 5.4 节）
            const func = decl_fn(b, c.callee, name, expected) ?? return call_failed(b, n, c);
            const cs = c.callee.span;
            if (cs.end > cs.begin + 1)
                code_index.index_fn_use(b.x.c, b.at(.{ .begin = cs.begin + 1, .end = cs.end }), func); // .from_ms(50) 的 from_ms
            return call_direct(b, n, func, null, c);
        },
        else => return call_value(b, n, check(b, c.callee, null), c.args), // f(x)：Fn / *fn 的值
    }
}

// a.b.c 的 a 哪里都没有
fn nowhere(b: *Body, n: *const ast.Node) bool {
    return switch (n.data) {
        .ident => |name| b.find_local(name) == null
            and !has_outer(b, name)
            and lookup(b.x.c, name, b.at(n.span)) == null,
        .field => |f| nowhere(b, f.base),
        else => false,
    };
}

// 类型里按名字调的函数（从正在查的类型往外一层层找）：with_self 为假时只找不带 self 的，为真时只找带 self 的；没有给 null
fn type_fn_call(b: *Body, n: *ast.Node, c: ast.Call, name: []const u8, with_self: bool) ?*hir.Expr {
    var tp = b.x.owner;
    while (tp) |t| {
        const nd = t.named() ?? break;
        if (method_of(b.x.c.w, t, name)) |mf| {
            if (has_self(mf.decl) == with_self) return call_direct(b, n, mf, null, c);
        }
        if (nd.generic_fns.get(name)) |gf| {
            if (has_self(gf) == with_self) {
                // LSP：名字先登记（实参推不出类型时 generic_call 提前返回，不会走到登记被调函数那一步）
                if (b.x.c.w.opts.index != null)
                    code_index.index_builtin(
                        b.x.c, b.at(c.callee.span), fmt.alloc_print(b.al(), $"fn {nd.display}.{gf.name}"), .method,
                        b.x.c.at_unit(nd.unit, gf.name_span)
                    );
                return generic_call(b, n, gf, nd.unit, t, c, null);
            }
        }
        tp = nd.outer;
    }
    return null;
}

// 同上，名字当值用（c.act(Edited, s, save)）；泛型的没有值
pub fn fn_of_type(b: *Body, name: []const u8, with_self: bool) ?*hir.Function {
    var tp = b.x.owner;
    while (tp) |t| {
        const nd = t.named() ?? break;
        if (method_of(b.x.c.w, t, name)) |f| { if (has_self(f.decl) == with_self) return f; }
        tp = nd.outer;
    }
    return null;
}

// 普通方法调用与成员判断共用接收者转换、字符串优先级和泛型实参推断。
pub fn call_builtin_method(
    b: *Body, n: *ast.Node, c: ast.Call, base: *hir.Expr, span: ast.Span, name: []const u8
) ?*hir.Expr {
    const recv = builtin_receiver(b, base, span) ?? return null;
    const s = builtin_method(b, recv.ty, name) ?? return null;
    if (s.generic) return generic_call(b, n, s.decl.!.data.fn_decl, s.owner, null, c, recv);
    const sf = s.func ?? return call_failed(b, n, c);
    const ssig = sf.ty ?? return call_failed(b, n, c);
    if (ssig.data.function.params.len == 0) return call_failed(b, n, c);
    const self = coerce(b, recv, ssig.data.function.params[0]);
    if (is_err(self.ty)) return call_failed(b, n, c); // 说过了（只读的切片上调要改它的）：别再接着说结果的类型不对
    return call_direct(b, n, sf, self, c);
}

// .{ xs, ys }.concat(a)、.{ "a", s }.join(a, "")：写着的一串同类型的值，找方法时当数组看（元组自己没有方法）
fn as_array(b: *Body, written: *const ast.Node, base: *hir.Expr) *hir.Expr {
    if (written.data != .anon_init or base.data != .struct_init or base.ty.data != .struct_) return base;
    const items = base.data.struct_init;
    if (base.ty.data.struct_.shape != .tuple or items.len == 0) return base;
    // 一段段的：&a、&b 指着的数组不一样长也行，都当切片
    const part = |t: *Type| => if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array)
        b.tt().slice(t.data.pointer.elem.data.array.elem, true) else t;
    var elem = part(items[0].ty);
    for x in items[1..] { elem = peer_type(b, elem, part(x.ty)) ?? return base; }
    if (elem.is_untyped() or is_err(elem)) return base;
    const out = mem.alloc(b.al(), *hir.Expr, items.len);
    for *to, x in out, items { to.* = coerce(b, x, elem); }
    return mk(b, b.tt().array(elem, items.len as u64), written.span, .{ .array_init = out });
}

// 内建类型的方法的接收者：切片原样；指向数组的指针、能取地址的数组变成整个数组的切片；别的不是
pub fn builtin_receiver(b: *Body, base: *hir.Expr, at: ast.Span) ?*hir.Expr {
    const tt = b.tt();
    switch (base.ty.data) {
        .slice => return base,
        .enum_ => return if (flags_enum(base.ty)) base else null,
        .int, .float, .decimal => return if (base.ty.is_untyped()) null else base, // 数：x.clamp(lo, hi)（没定类型的字面量先写 as）
        .pointer => |p| {
            if (p.many or p.elem.data != .array) return null;
            return coerce(b, base, tt.slice(p.elem.data.array.elem, p.is_const));
        },
        .array => |a| {
            // [_][]const u8{ "a", "b" }.join(a, ", ")、f().contains(x)：放成临时值（活到所在的块结束），同 &T{ … }
            if (!is_place(base) and b.func == null) return null;
            const ptr = if (is_place(base)) addr_of(b, base, at) else temporary_addr(b, base, true, at, at);
            return coerce(b, ptr, tt.slice(a.elem, ptr.ty.data.pointer.is_const));
        },
        else => return null,
    }
}

// 内建类型的方法（syntax.md 第 8 节：s.trim()、xs.contains(x)、x.clamp(lo, hi)；只来自 std 固定的模块，用户不能加）：
// 字节的切片先找 std.core.text.str（按字符串的意思）、再找 std.core.collections.slice，别的切片只找后者；整数、浮点、十进制找 std.core.math.num；要是 pub 的函数
pub fn builtin_method(b: *Body, recv: *Type, name: []const u8) ?*Symbol {
    const flags = flags_enum(recv);
    if (flags and name != "has_all" and name != "has_any") return null;
    if (flags or recv.data == .int or recv.data == .float or recv.data == .decimal) {
        const s = std_decl(b.x.c.w, "std.core.math.num", name) ?? return null;
        return if (s.kind == .fn_ and s.is_pub) s else null;
    }
    if (recv.data != .slice) return null;
    const e = recv.data.slice.elem;
    const bytes = e.data == .int and e.data.int.bits == 8 and !e.data.int.is_signed;
    const mods = [_][]const u8{ "std.core.text.str", "std.core.collections.slice" };
    for mod in mods {
        if (!bytes and mod == "std.core.text.str") continue;
        const s = std_decl(b.x.c.w, mod, name) ?? continue;
        if (s.kind == .fn_ and s.is_pub and (e.data == .slice or !takes_slices(s))) return s;
    }
    return null;
}

// 接的是一串切片的（parts.concat(a)）：xs.concat(ys) 不是它，照没有这个方法说
fn takes_slices(s: *const Symbol) bool {
    const f = (s.decl ?? return false).data.fn_decl;
    if (!s.generic or f.params.len == 0) return false;
    const t = f.params[0].ty ?? return false;
    return t.data == .slice_type and t.data.slice_type.elem.data == .slice_type;
}

// 造一个 t 要写的字段：'.io = …, .a = …'。没有默认值的多于三个的给空的——那样的多半不是给人直接写的
fn needed_fields(b: *Body, t: *const Type) []const u8 {
    if (t.data != .struct_) return "";
    var out: []const u8 = "";
    var many: usize = 0;
    for f in t.data.struct_.fields.items {
        if (f.default != null or f.late != 0) continue;
        many += 1;
        out = if (many == 1) fmt.alloc_print(b.al(), $".{f.name} = …")
            else fmt.alloc_print(b.al(), $"{out}, .{f.name} = …");
    }
    return if (many > 3) "" else out;
}

// Date.new(y, m, 1) → Date{ .year = y, .month = m, .day = 1 }：实参和没有默认值的字段一样多的
fn fields_in_order(b: *Body, t: *const Type, f: ast.FieldExpr, c: ast.Call) ?[]const u8 {
    var out: []const u8 = "";
    var i: usize = 0;
    for x in t.data.struct_.fields.items {
        if (x.default != null or x.late != 0) continue;
        if (i == c.args.len) return null;
        out = fmt.alloc_print(b.al(), $"{out}{if (i == 0) "" else ", "}.{x.name} = {n_text(b, c.args[i].span)}");
        i += 1;
    }
    return if (i == c.args.len) fmt.alloc_print(b.al(), $"{n_text(b, f.base.span)}{{ {out} }}") else null;
}

// 结构体的字段都有默认值（T{} 就能写）
pub fn all_defaults(t: *const Type) bool {
    if (t.data != .struct_) return false;
    for f in t.data.struct_.fields.items { if (f.default == null and f.late == 0) return false; }
    return true;
}

// 交给 @like(F) 的 .{ a, 10 }：元素照函数 F 的参数定类型，10 不用写 as u32。who 是给 f 的那个实参怎么写的（报错时说）
fn like_params(b: *Body, a: *ast.Node, params: []*Type, who: []const u8) *hir.Expr {
    const items = a.data.anon_init;
    for it in items { if (it.name.len != 0 or it.spread) return check(b, a, null); }
    if (items.len != params.len) {
        rep(
            b, "S010", a.span,
            $"{if (who.len > 0 and who.len < 40) who else "the function"} takes {params.len} argument{if (params.len == 1) "" else "s"}, this tuple has {items.len}"
        );
        return error_expr(b, a.span);
    }
    return anon_like(b, a, items, null, params);
}

// @releases 的函数（json.free(T, a, v)）：交给它的局部变量算放掉了，S106 不管它们了
fn given_away(func: *const hir.Function, args: []*hir.Expr) []*hir.Expr {
    if (func.releases and func.owner == null) for x in args { if (x.data is .local l) l.released = true; };
    return args;
}

// 向量、矩阵没有自己的函数：照写的那句在这里怎么写
fn vector_function(b: *Body, t: *Type, f: ast.FieldExpr, c: ast.Call) ?[]const u8 {
    const v = if (t.data is .vector x) x else return null;
    const texts = mem.alloc(b.al(), []const u8, c.args.len);
    for *out, x in texts, c.args { out.* = n_text(b, x.span); }
    const square: usize = if (v.rows == 0 or v.rows * v.rows != v.len) 0 else v.rows as usize;
    return spelling.on_vector_type(b.al(), f.name, n_text(b, f.base.span), square, texts);
}

// 类型上的函数 Vec2.len(…)：self 也要自己传；Shape.area(&x)：接口的方法对具体的类型调
fn static_call(b: *Body, n: *ast.Node, t: *Type, f: ast.FieldExpr, c: ast.Call) *hir.Expr {
    if (t.data == .interface_) return iface_static_call(b, n, t.data.interface_, f, c);
    if (t.named()) |nd| {
        if (nd.generic_fns.get(f.name)) |gf| return generic_call(b, n, gf, nd.unit, t, c, null);
    }
    const func = (if (t.named() != null) method_here(b, t, f.name, f.name_span) else null);
    if (func == null) {
        if (is_err(t)) { // 类型报过错的不再连带
        } else if ((f.name == "init" or f.name == "new" or f.name == "create") and all_defaults(t)) {
            // T.init()：没有这个函数、字段都有默认值——空的字面量就是
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': every field has a default, so start from '{tname(b, t)}{{}}' (or '.{{}}' where the type is known)"
            );
            fix(b, "write '{}'", .{ .begin = f.base.span.end, .end = n.span.end }, "{}");
            code_index.index_guessed_member(b, f.name_span, t, f.name, .function);
            for x in c.args { skip_expr(b, x); }
            return mk(b, t, n.span, .undef); // 要的就是一个 T：照它接着查
        } else if (t.data == .union_ and t.data.union_.variant_index(f.name) != null) {
            // Shape.circle(2.0)（别的语言里造联合体的值）：这里是字面量
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': a union value is written '{tname(b, t)}{{ .{f.name} = … }}' (or '.{{ .{f.name} = … }}' where the type is known)"
            );
            if (c.args.len == 1) {
                const cx = b.x.c;
                const new = fmt.alloc_print(
                    b.al(), $"{cx.span_text(b.at(f.base.span))}{{ .{f.name} = {cx.span_text(b.at(c.args[0].span))} }}"
                );
                cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
            }
        } else if ((t.is_int() or t.is_float()) and spelling.parses(f.name)) { // f64.parse(s)、i32.from_str(s)
            const ty = tname(b, t);
            const cx = b.x.c;
            const arg = if (c.args.len != 0) cx.span_text(b.at(c.args[0].span)) else "s";
            const new = if (t.is_int()) fmt.alloc_print(b.al(), $"fmt.parse_int({ty}, {arg}, 10)")
                else fmt.alloc_print(b.al(), $"fmt.parse_float({ty}, {arg})");
            rep(b, "S012", f.name_span, $"{ty} has no function '{f.name}': write 'try {new}' (import std.core.fmt)");
            if (c.args.len == 1) cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        } else if (vector_function(b, t, f, c)) |new| { // Mat4.identity()、Mat3.from_cols(x, y, z)
            rep(b, "S012", f.name_span, $"{tname(b, t)} has no function '{f.name}': write '{new}'");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        } else if (t.data == .enum_ and spelling.parses(f.name)) { // Color.parse(s)
            const cx = b.x.c;
            const arg = if (c.args.len != 0) cx.span_text(b.at(c.args[0].span)) else "s";
            const new = fmt.alloc_print(b.al(), $"fmt.parse_enum({cx.span_text(b.at(f.base.span))}, {arg})");
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': '{new}' finds the member with this name, null when there's none (import std.core.fmt)"
            );
            if (c.args.len == 1) cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        } else if (spelling.beside_type(b.x.c, b.at(f.name_span), t, f.name)
                ?? spelling.beside_named(b.x.c, f.base, f.name)) |own| { // Regex.compile(…)、http.Server.listen(…)：是它那个模块的函数
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': it's a function of its module, '{own}(…)'"
            );
            fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), c.callee.span, own);
        } else if (t.data == .enum_ and c.args.len == 0
                and f.name in .{ "values", "all", "iter", "members", "variants", "entries", "items", "get_values" }) {
            const new = fmt.alloc_print(b.al(), $"enum_values({b.x.c.span_text(b.at(f.base.span))})");
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': its members, in order, are '{new}' (import std.core.collections.{{enum_values}})"
            );
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        } else if (f.name in .{ "init", "new", "create" } and needed_fields(b, t).len != 0) {
            // Client.init(a)：没有造它的函数，照字段写
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': it's made of its fields, '{tname(b, t)}{{ {needed_fields(b, t)} }}'"
            );
            if (fields_in_order(b, t, f, c)) |new| // 按先后对上的：是猜的
                b.x.c.guess(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        } else {
            spelling.no_member(
                b, "S012", f.name_span, $"{tname(b, t)} has no function \'{f.name}'", t, f.name, true
            );
        }
        code_index.index_guessed_member(b, f.name_span, t, f.name, .function); // Ops.rows(…)：类型参数上的函数
        return call_failed(b, n, c);
    }
    return call_direct(b, n, func, null, c);
}

// method_of，签名这时才定的泛型类型的方法：定的时候报的错（返回类型里算出来的 #compile_error）说是谁用的
fn method_here(b: *Body, t: *Type, name: []const u8, at: ast.Span) ?*hir.Function {
    const w = b.x.c.w;
    const first = w.diags.items.len;
    const func = method_of(w, t, name);
    if (w.diags.items.len > first)
        w.note_since(first, b.at(at), fmt.alloc_print(b.al(), $"'{name}' of {tname(b, t)} is used here"));
    return func;
}

// recv.name(args…)：按名字调方法（self 自动取地址同 x.f()），给 for 的迭代器、查询用；没有这个方法报 S012、给 null
pub fn method_call(b: *Body, recv: *hir.Expr, name: []const u8, args: []const *hir.Expr, at: ast.Span) ?*hir.Expr {
    var t = recv.ty;
    if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
    const func = method_here(b, t, name, at);
    const sig: ?*Type = if (func != null) func.ty else null;
    if (sig == null or sig.data.function.params.len == 0) {
        rep(b, "S012", at, $"{tname(b, recv.ty)} has no method '{name}'");
        return null;
    }
    note_first_call(b, func.!, at);
    const ps = sig.data.function.params;
    const self = self_value(b, recv, ps[0], t, at, name) ?? return null;
    var all = List(*hir.Expr).init(b.al());
    all.push(self);
    for a, i in args, [0..) {
        if (i + 1 < ps.len) all.push(coerce(b, a, ps[i + 1]));
    }
    return keeps_queries(
        b, mk(b, sig.data.function.ret, at, .{ .call = .{ .callee = func.!, .args = all.to_owned_slice() } })
    );
}

// 泛型类型实例的方法第一次在哪里调、谁调的（方法体里报错时附注指到这里，再一层层往外：note_made_chain）
fn note_first_call(b: *Body, func: *hir.Function, at: ast.Span) void {
    if (func.owner == null or b.x.c.w.first_call.contains(func)) return;
    b.x.c.w.first_call.put(b.al(), func, b.used_at(at));
    if (func.made_in == null) func.made_in = b.func;
}

// S017：不是 pub 的，附注指到声明。of 上有个 pub 的方法登记过也叫这个（Queue 内部的 take，公开的是 get）：说那个
fn not_pub(
    b: *Body, at: ast.Span, display: []const u8, unit: u32, decl: ast.Span, of: ?*const types.Named, written: ast.Span
) void {
    if (of) |nd| if (spelling.method_called(nd, n_text(b, written))) |own| {
        rep(b, "S017", at, $"'{display}' is not pub, it's for inside its type: what you call from here is '{own}'");
        fix(b, fmt.alloc_print(b.al(), $"change to '{own}'"), written, own);
        return;
    };
    rep(b, "S017", at, $"'{display}' is not pub");
    b.x.c.note(.{ .unit, .begin = decl.begin, .end = decl.end }, "declared here");
    const units = b.x.c.w.prog.units.items;
    if (unit >= units.len or units[unit].package != b.x.c.src().package) return;
    const name = if (display.last_index_of(".")) |i| display[i + 1 ..] else display;
    spelling.pub_fix(b.x.c, name, .{ .unit, .begin = decl.begin, .end = decl.end });
}

fn has_self(d: *const ast.FnDecl) bool {
    return d.params.len != 0 and d.params[0].name == "self";
}

// 方法、运算符的 self（what 是报错里的名字）：要 T 给值（经指针的解一层），要 *T / *const T 自动取地址（要能取、要改时要能改）；
// 参数不是 self 的形式返回空（调用处报）；取不了地址、不能改报错返回空
pub fn self_value(b: *Body, base: *hir.Expr, self_t: *Type, t: *Type, at: ast.Span, what: []const u8) ?*hir.Expr {
    if (self_t == t) return if (base.ty.data == .pointer) mk_at(b, t, base.span, .{ .deref = base }) else base;
    const shown = if (t.named()) |nt| nt.display else tname(b, t);
    if (self_t.data != .pointer or self_t.data.pointer.elem != t or self_t.data.pointer.many) { // 第一个参数不是自己这个类型
        if (!is_err(self_t) and !is_err(t))
            rep(b, "S012", at, $"'{shown}.{what}' has no self parameter; call it as '{shown}.{what}(…)'");
        return null;
    }
    const sp = self_t.data.pointer;
    if (base.ty.data == .pointer) {
        if (base.ty.data.pointer.is_const and !sp.is_const) {
            rep(b, "S009", at, $"'{what}' takes *{shown} but this is a *const pointer");
            return null;
        }
        return coerce(b, base, self_t);
    }
    if (!is_place(base)) {
        // 临时的值（a.moved(1, 2) 的结果、字面量）：只读着用的放进一个临时的位置、取它的地址，一串方法能接着写；
        // 要改 self 的不行——改的是谁也看不到的临时值，多半写错了
        if (sp.is_const) return mk_at(b, self_t, base.span, .{ .addr_of = base });
        rep(
            b, "S016", at,
            $"'{what}' changes self (takes *{shown}), and this is a temporary value: the change would be lost; {first_piece(b, base, what) ?? "store it in a variable first"}"
        );
        return null;
    }
    if (!sp.is_const and !is_mutable(base)) {
        if (base.data == .local and loop_item(b.x.c, base.data.local.span)) { // for t in xs { t.join(); }：t 是那一项的拷贝
            const l = base.data.local;
            rep(
                b, "S009", at,
                $"'{what}' changes self (takes *{shown}), and '{l.name}' is the loop's item (a copy): loop over pointers, 'for *{l.name} in …'"
            );
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write 'for *{l.name} in'"),
                .{ .unit = l.span.unit, .begin = l.span.begin, .end = l.span.begin }, "*"
            );
            return null;
        }
        const root = root_of(base);
        if (root.data == .local and root.data.local.is_param) { // fn add(self: Todo, …) { self.items.push(x); }：参数是一份拷贝
            const l = root.data.local;
            const own = tname(b, l.ty);
            if (l.name == "self")
                rep(
                    b, "S009", at,
                    $"'{what}' changes a part of self, and 'self: {own}' is a copy of the caller's: write 'self: *{own}'"
                )
            else rep(
                b, "S009", at,
                $"'{what}' changes what it's called on (takes *{shown}), and '{l.name}' is a parameter, a copy: take a pointer ('{l.name}: *{own}'), or copy it into a 'var'"
            );
            return null;
        }
        if (root.data == .local and copied_out(
            b, root.data.local, at, fmt.alloc_print(b.al(), $"'{what}' changes self (takes *{shown}), and")
        )) return null;
        rep(b, "S009", at, $"'{what}' changes self (takes *{shown}); declare the variable with 'var'");
        if (root.data == .local) var_fix(b, root.data.local);
        return null;
    }
    if (unaligned_place(base)) {
        rep(
            b, "S016", at,
            $"'{what}' takes a pointer to self, and a field of a '@layout(.packed)' struct may be unaligned; copy it into a variable first"
        );
        return null;
    }
    if (base.data == .local) base.data.local.used = true;
    return mk_at(b, self_t, base.span, .{ .addr_of = base });
}

// line.split("#").next()：要的是分隔符前面那一段，s.before("#") 就是；不是这种写法的是 null
fn first_piece(b: *Body, base: *const hir.Expr, what: []const u8) ?[]const u8 {
    if (what != "next") return null;
    const text = b.x.c.span_text(base.span);
    if (!text.ends_with(")") or text.contains("\n")) return null;
    if (text.ends_with(".lines()"))
        return fmt.alloc_print(
            b.al(), $"the first line is '{text.before(".lines()")}.before(\"\\n\")' (all of it when there's only one)"
        );
    const at = text.last_index_of(".split(") ?? return null;
    return fmt.alloc_print(
        b.al(),
        $"the part in front of the first one is '{text[0..at]}.before({text[at + ".split(".len ..]}' (all of it when there's none)"
    );
}

// 里面是一段文字的（List(u8)）：有 items 字段、它是字节的切片
fn text_items(b: *Body, t: *Type) bool {
    if (t.data != .struct_) return false;
    const st = t.data.struct_;
    const i = st.field_index("items") ?? return false;
    return st.fields.items[i].ty.data == .slice
        and types.is_string(b.tt().slice(st.fields.items[i].ty.data.slice.elem, true));
}

// 直接调一个函数：fn 带回调、表达式 lambda 时贴进来，别的照普通的调
pub fn call_direct(b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call) *hir.Expr {
    if (func.owner != null and func.unit != b.x.c.unit and !func.decl.is_pub) { // 别的模块里类型的方法：要是 pub 的
        const name = if (c.callee.data is .field x) x.name_span else c.callee.span;
        not_pub(b, c.callee.span, func.display, func.unit, func.decl.name_span, func.owner.named(), name);
        return error_expr(b, n.span);
    }
    deprecated_use(b.x.c, deprecated_in(func.decl.attrs), func.decl.name, b.at(c.callee.span));
    if (func.on_gpu) {
        rep(
            b, "S025", c.callee.span,
            $"'{func.decl.name}' runs on the GPU: load it by name and dispatch it, 'var k = try dev.kernel(#gpu_module(\"…\"), \"{func.decl.name}\"); try k.dispatch(.{{ … }}, .{{ x, y, z }})'"
        );
        return error_expr(b, n.span);
    }
    const self_n: usize = if (self_arg != null) 1 else 0;
    if (wants_paste(b, func)) return paste_call(b, n, func, self_arg, c, &.{});
    return call_fn(b, n, func, self_arg, c.args, self_n);
}

// for x in xs { g.spawn(|| => work(x)); }：lambda 捕获的是 x 的地址，跑起来的时候循环已经走到后面几轮（或者走完了），几个任务看见的
// 是同一个、末尾的那个 x。收 lambda 的函数标着 @runs_later（返回以后才跑）、x 声明在循环里，就报 S119。
// 这一轮里自己等完的不报：组（接收者）声明在循环里，或者结果放进循环里的变量（var t = try thread.spawn(…); t.join();）
fn loop_captures(
    b: *Body, n: *ast.Node, func: *hir.Function, args: []const *hir.Expr, written: []const *ast.Node
) void {
    if (b.loops.items.len == 0) return;
    const outside = b.loops.items[^1].outside;
    if (func.owner != null and args.len != 0) {
        const of = if (args[0].data == .addr_of) args[0].data.addr_of else args[0];
        if (place_local(of)) |l| { if (l.depth > outside) return; }
    }
    for e in args {
        if (address_in_loop(b, e, outside)) |l| { // spawn(a, .{}, serve, .{ room, &s })：s 是这一轮的，线程跑起来时它已经没了
            warn_unless_waited(
                b, "S119", n.span,
                $"'&{l.name}' points at a variable of this turn of the loop, and what '{func.decl.name}' starts goes on after the turn is over: hand over the value, or a copy of its own ('mem.new(a, {l.name})')"
            );
            return;
        }
        const made = closure_in(e) ?? continue;
        var typed: []const u8 = "";
        var names: []const u8 = "";
        var quoted: []const u8 = "";
        var count: usize = 0;
        for l in made.func.captured {
            if (l.depth <= outside or !owns(b, l) or l.name.starts_with("__")) continue; // 外层函数的：这个循环走多少轮它都在
            const sep = if (count == 0) "" else ", ";
            typed = fmt.alloc_print(b.al(), $"{typed}{sep}{l.name}: {tname(b, l.ty)}");
            names = fmt.alloc_print(b.al(), $"{names}{sep}{l.name}");
            quoted = fmt.alloc_print(b.al(), $"{quoted}{if (count == 0) "" else " and "}'{l.name}'");
            count += 1;
        }
        if (count == 0) continue;
        const values = if (count == 1) fmt.alloc_print(b.al(), $".{{{names}}}")
            else fmt.alloc_print(b.al(), $".{{ {names} }}");
        const what = if (count == 1) "itself" else "themselves";
        warn_unless_waited(
            b, "S119", n.span,
            $"this lambda runs after '{func.decl.name}' returns and looks at {quoted} {what}, which the next turn of the loop has changed by then: hand {if (count == 1) "it over as an argument" else "them over as arguments"}, '|{typed}| => …, {values}'"
        );
        if (b.binding) return;
        // || => …、后面没写参数的：补上就行
        const lam = lambda_in(written) ?? return;
        if (lam.data.lambda.params.len != 0 or written[^1] != lam) return;
        const at = b.at(lam.span);
        if (!b.x.c.span_text(at).starts_with("||")) return;
        b.x.c.w.fix(fmt.alloc_print(b.al(), $"hand {quoted} over as {if (count == 1) "an argument" else "arguments"}"),
            &.{
                .{
                    .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin + 2 },
                    .text = fmt.alloc_print(b.al(), $"|{typed}|")
                },
                .{
                    .span = .{ .unit = at.unit, .begin = at.end, .end = at.end },
                    .text = fmt.alloc_print(b.al(), $", {values}")
                }
            });
        return;
    }
}

// 当参数交过去的一组（.{ room, &s }）里，指着这个循环里的局部变量的那个
fn address_in_loop(b: *Body, e: *hir.Expr, outside: u32) ?*hir.Local {
    switch (e.data) {
        .cast => |c| return address_in_loop(b, c.value, outside),
        .struct_init => |xs| {
            for x in xs { if (address_in_loop(b, x, outside)) |l| return l; }
            return null;
        },
        .addr_of => |x| {
            const l = place_local(x) ?? return null;
            return if (l.depth > outside and owns(b, l) and !l.name.starts_with("__")) l else null;
        },
        else => return null
    }
}

fn closure_in(e: *hir.Expr) ?hir.MakeClosure {
    return switch (e.data) {
        .make_closure => |m| m,
        .stmt_expr => |x| if (x.value) |v| closure_in(v) else null,
        .cast => |c| closure_in(c.value),
        else => null
    };
}

fn lambda_in(written: []const *ast.Node) ?*ast.Node {
    for a in written { if (a.data == .lambda) return a; }
    return null;
}

// “3 arguments”、“3 to 4 arguments”（后面的有默认值）。first：前面不用写的（self）有几个
pub fn how_many(b: *Body, ps: []const ast.Param, first: usize) []const u8 {
    const most = ps.len - first;
    var least = most;
    while (least > 0 and ps[first + least - 1].value != null) least -= 1;
    const plural = if (most == 1) "" else "s";
    return if (least == most) fmt.alloc_print(b.al(), $"{most} argument{plural}")
        else fmt.alloc_print(b.al(), $"{least} to {most} argument{plural}");
}

// 参数类型写出来的名字的最后一段（Io、mem.Allocator 的 Allocator）
fn param_kind(p: *const ast.Param) []const u8 {
    const t = p.ty ?? return "";
    return switch (t.data) { .ident => |n| n, .field => |f| f.name, else => "" };
}

// 这个实参写的是不是分配器：就是看得见的那个、testing.allocator() 这样要一个的，或者类型是它的局部变量
pub fn gives_allocator(b: *Body, x: *ast.Node, seen: ?[]const u8) bool {
    const text = n_text(b, x.span);
    if (text == (seen ?? "") or text.ends_with("allocator()") or text.ends_with("gpa()")) return true;
    const t = path_type(b, x) ?? return false;
    return is_err(t) or tname(b, t).ends_with("Allocator"); // 类型报过错的（mem 没 import）不猜它不是
}

// 这个实参写的是不是怎么等（io.blocking()、io.current()、sim.io()、self.io、一个类型是 Io 的变量）
fn gives_io(b: *Body, x: *ast.Node) bool {
    const text = n_text(b, x.span);
    for end in ([_][]const u8{ "blocking()", "current()", ".io", ".io()" }) { if (text.ends_with(end)) return true; }
    const t = path_type(b, x) ?? return false;
    return tname(b, t).ends_with("Io");
}

// 名字里带着这个字段名的方法：stream → respond_stream、count → count_all。没有、不止一个是空的
fn method_around(b: *Body, f: *const ast.FieldExpr) []const u8 {
    const t = path_type(b, f.base) ?? return "";
    const nd = t.named() ?? return "";
    const tail = fmt.alloc_print(b.al(), $"_{f.name}");
    const head = fmt.alloc_print(b.al(), $"{f.name}_");
    var found: []const u8 = "";
    for m in nd.methods {
        const name = m.key;
        if (!name.ends_with(tail) and !name.starts_with(head)) continue;
        if (found.len != 0) return "";
        found = name;
    }
    return found;
}

/// 最前面的“怎么等”（Io）、“内存从哪来”（分配器）没写，补上以后个数就对的：补什么、补在第几个实参前面
pub const Lead = struct {
    text: []const u8, // io.blocking()、a，两个都少的是 io.blocking(), a
    at: usize,
    why: []const u8,
    plain: bool, // 占着那个位置的实参一看就是别的东西（字面量、分配器、知道类型的变量）：个数碰巧对得上时也是少了
};

/// ps 是 self 之后的参数
pub fn lead_missing(b: *Body, n: *ast.Node, ps: []const ast.Param, args: []*ast.Node) ?Lead {
    if (ps.len == 0) return null;
    const wants_io = param_kind(&ps[0]) == "Io";
    const second: usize = if (wants_io) 1 else 0;
    const wants_alloc = ps.len > second and param_kind(&ps[second]) == "Allocator";
    if (!wants_io and !wants_alloc) return null;
    const name = if (mem_allocator(b.x.c.w)) |t| allocator_for(b, n, t) else null;
    const no_io = wants_io and (args.len == 0 or !gives_io(b, args[0]));
    const at: usize = if (wants_io and !no_io) 1 else 0;
    const no_alloc = wants_alloc and (args.len <= at or !gives_allocator(b, args[at], name));
    if (!no_io and !no_alloc) return null;
    if (no_alloc and name == null) return null; // 手边没有分配器：补不出来
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    const got = args.len + no_io as usize + no_alloc as usize;
    if (got < needed or got > ps.len) return null;
    const io_name = if (no_io) visible_io(b) else "";
    const text = if (no_io and no_alloc) fmt.alloc_print(b.al(), $"{io_name}, {name.!}")
        else if (no_io) io_name
        else name.!;
    const what = if (no_io and no_alloc)
        fmt.alloc_print(b.al(), $"'{ps[0].name}' says how it waits and '{ps[1].name}' is where its memory comes from")
        else if (no_io) fmt.alloc_print(b.al(), $"'{ps[0].name}' says how it waits")
        else fmt.alloc_print(b.al(), $"'{ps[second].name}' is where its memory comes from");
    return .{
        .text, .at, .plain = args.len > at and plainly_other(b, args[at], name),
        .why = fmt.alloc_print(b.al(), $"{what}: pass '{text}' {if (at == 0) "first" else "after it"}")
    };
}

// 看得见的 Io（变量、self 的字段）；没有的是 io.blocking()
fn visible_io(b: *Body) []const u8 {
    var p: ?*Body = b;
    while (p) |o| {
        for l in o.names.items { if (!l.local.hidden and tname(b, l.local.ty).ends_with(".Io")) return l.local.name; }
        p = o.parent;
    }
    return "io.blocking()";
}

// 占着 Io、分配器的位置的这个实参一看就是别的东西
fn plainly_other(b: *Body, x: *ast.Node, alloc: ?[]const u8) bool {
    if (gives_allocator(b, x, alloc)) return true; // 该写 Io 的地方写了分配器
    switch (x.data) {
        .int_lit, .float_lit, .char_lit, .string_lit, .istring, .anon_init, .typed_init, .lambda => return true,
        else => {},
    }
    const t = path_type(b, x) ?? return false;
    return t.is_numeric() or t.data in .{ .slice, .bool_, .array, .enum_ };
}

// 别的模块里的函数用错了（个数不对）：它在哪、说明的头一句。没写说明的不挂
fn doc_note(b: *Body, d: *const ast.FnDecl, unit: u32) void {
    if (unit != b.x.c.unit) spelling.declared_note(b, d, unit);
}

// 这个实参写的是不是一个类型：Note、[]const u8、struct { … }、List(u8)
pub fn names_type(b: *Body, n: *ast.Node) bool {
    return switch (n.data) {
        .container_type, .slice_type, .ptr_type, .array_type, .optional_type, .error_union_type => true,
        .ident, .field, .call => as_type_name(b.ctx(), n) != null,
        else => false,
    };
}

// Size(1, 2)、math.Vec3(1, 2, 3)（别的语言里的构造）：个数和字段对得上的说出配上字段名的样子，带改法。shown 是这个类型怎么写的
fn type_called(b: *Body, n: *ast.Node, c: ast.Call, shown: []const u8) void {
    const t = as_type_name(b.ctx(), c.callee);
    const inner = if (t) |x| (if (x.data == .vector) in_order(b, c.args) else by_field_name(b, x, c.args)) else null;
    if (t != null and t.data == .enum_ and c.args.len == 1) { // Color(1)：数变成枚举写 as
        const new = fmt.alloc_print(b.al(), $"{n_text(b, c.args[0].span)} as {shown}");
        rep(b, "S011", c.callee.span, $"'{shown}' is an enum: a number becomes one with 'as' ('{new}')");
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    } else if (inner) |named| {
        const new = fmt.alloc_print(b.al(), $"{shown}{{ {named} }}");
        rep(b, "S011", c.callee.span, $"'{shown}' is a type; initialize it with '{new}'");
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    } else rep(b, "S011", c.callee.span, $"'{shown}' is a type; initialize it with '{shown}{{ … }}'");
}

// 实参照写的次序排开：Vec2(x, y) → Vec2{ x, y }
fn in_order(b: *Body, args: []const *ast.Node) ?[]const u8 {
    if (args.len == 0) return null;
    const c = b.x.c;
    return c.span_text(b.at(args[0].span.to(args[^1].span)));
}

// mem.dupe(a, v)、mem.alloc(a, n)：分配器后面少写了元素的类型。at 是补在哪，text 是补什么（看不出来的是 T）
const MissingType = struct { at: ast.Span, text: []const u8, known: bool };
fn missing_type(b: *Body, ps: []const ast.Param, args: []*ast.Node) ?MissingType {
    if (ps.len < 3 or args.len == 0 or !is_type_kw(ps[1].ty)) return null;
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    if (args.len + 1 != needed) return null;
    const seen = if (mem_allocator(b.x.c.w)) |at| visible_allocator(b, at) else null;
    if (!gives_allocator(b, args[0], seen)) return null;
    if (args.len > 1 and names_type(b, args[1])) return null; // 类型写了，少的是后面的
    const at: ast.Span = .{ .begin = args[0].span.end, .end = args[0].span.end };
    const unknown = MissingType{ .at, .text = ps[1].name, .known = false };
    if (args.len < 2) return unknown;
    const want = ps[2].ty ?? return unknown;
    var ty = glimpse_type(b, args[1]) ?? return unknown;
    if (want.data == .slice_type) ty = switch (ty.data) {
        .slice => |x| x.elem,
        .array => |x| x.elem,
        .pointer => |x| if (x.elem.data is .array y) y.elem else return unknown,
        else => return unknown,
    };
    return if (ty.is_untyped()) unknown else .{ .at, .text = tname(b, ty), .known = true };
}

// rng.range(0, n)、json.free(a, config)：头一个参数是类型、没写。照别的实参的类型（n、config），都是字面量的照这个调用要的类型；看不出来是 null
fn leading_type(b: *Body, ps: []const ast.Param, args: []*ast.Node) ?*Type {
    if (ps.len < 2 or args.len == 0 or !is_type_kw(ps[0].ty) or names_type(b, args[0])) return null;
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    if (args.len + 1 != needed) return null;
    var takes = false; // 后面有参数就是这个类型的
    for p, i in ps[1..], [0..) {
        const ty = p.ty ?? continue;
        if (i >= args.len or ty.data != .ident or ty.data.ident != ps[0].name) continue;
        takes = true;
        const seen = glimpse_type(b, args[i]) ?? continue;
        if (!seen.is_untyped() and !is_err(seen)) return seen;
    }
    const want = b.wants ?? return null;
    return if (takes and want.is_numeric() and !want.is_untyped()) want else null;
}

// total.load()、n.fetch_add(1)：少的是内存序。照 C++ 不写时的意思补 .seq_cst（最稳的那个）
fn memory_order_fix(b: *Body, n: *const ast.Node, ps: []const ast.Param, unit: u32, got: usize) void {
    if (got + 1 != ps.len) return;
    const names = spelling.members_of(b.x.c.w, unit, ps[got].ty ?? return) ?? return;
    if (!names.contains(".seq_cst")) return;
    const at = ast.Span{ .begin = n.span.end - 1, .end = n.span.end - 1 };
    fix(b, "write '.seq_cst' (the strictest order)", at, if (got == 0) ".seq_cst" else ", .seq_cst");
}

// 少写的那个参数是枚举（total.load() 少了内存序）：列出有哪几个可写
fn choices(b: *Body, p: *const ast.Param, unit: u32) []const u8 {
    const names = spelling.members_of(b.x.c.w, unit, p.ty ?? return "") ?? return "";
    return fmt.alloc_print(b.al(), $"'{p.name}' is one of {names}");
}

// xs.sum(|x| => x.n)：别的语言的 sum 收一个函数，这里先取出来再加
fn sum_of_each(b: *Body, args: []*ast.Node, at_call: *ast.Node) []const u8 {
    const c = if (at_call.data is .call x) x else return "";
    const f = if (c.callee.data is .field x) x else return "";
    if (args.len != 1 or args[0].data != .lambda or !(f.name in .{ "sum", "min", "max" })) return "";
    return fmt.alloc_print(
        b.al(),
        $": it takes the numbers themselves; for something of each one 'seq.items({n_text(b, f.base.span)}).map({n_text(b, args[0].span)}).{f.name}()' (import std.core.seq)"
    );
}

// s.recv_from(io, &buf, .{ .timeout = d })：多给了一个，它又有个带时限的兄弟（recv_from_within）
fn limited_twin(b: *Body, at_call: *ast.Node) []const u8 {
    const c = if (at_call.data is .call x) x else return "";
    const f = if (c.callee.data is .field x) x else return "";
    const t0 = glimpse_type(b, f.base) ?? return "";
    const t = if (t0.data == .pointer) t0.data.pointer.elem else t0;
    const twin = fmt.alloc_print(b.al(), $"{f.name}_within");
    const m = method_of(b.x.c.w, t, twin) ?? return "";
    const last = m.decl.params[^1].name;
    return fmt.alloc_print(b.al(), $"with a time limit it's '{twin}(…, {last})', {last} being a 'time.Duration'");
}

// line.starts_with($"{key}=")、strip_prefix、ends_with、strip_suffix 收运行时才排得出来的字（2026-12-30 自己定的，同 $"…" == s）：
// 不拼一个字符串出来，边排边比（std.core.fmt.print）
fn ends_of_text(b: *Body, n: *ast.Node, c: ast.Call) ?*hir.Expr {
    const f = if (c.callee.data is .field x) x else return null;
    if (c.args.len != 1 or c.args[0].data != .istring or f.name not in .{
        "starts_with", "ends_with", "strip_prefix", "strip_suffix"
    })
        return null;
    const t = glimpse_type(b, f.base) ?? return null;
    if (!types.is_string(t) or at_compile_time(b) or checks_clean(b, c.args[0])) return null;
    const w = b.x.c.w;
    const name = if (f.name in .{ "ends_with", "strip_suffix" }) "before_suffix" else "past_prefix";
    const way = (if (std_decl(w, "std.core.fmt.print", name)) |s| s.func else null) ?? return null;
    if (std_decl(w, "std.core.text.str", f.name)) |s|
        if (s.func) |own| code_index.index_fn_use(b.x.c, b.at(f.name_span), own);
    const rest = paste_call(
        b, n, way, null, .{ .callee = n, .args = mem.dupe(b.al(), *ast.Node, &.{ f.base, c.args[0] }) }, &.{}
    );
    return if (f.name.starts_with("strip_") or is_err(rest.ty)) rest else has_value(b, rest, n.span);
}

// 参数个数不对时接在后面的半句：参数都叫什么（m.put("a", 1) 少了头一个 a），少的多半是哪个、写什么。
// first：前面不用写的（self）有几个
fn param_names(
    b: *Body,
    ps: []const ast.Param,
    unit: u32,
    first: usize,
    args: []*ast.Node,
    at_call: *ast.Node
) []const u8 {
    if (ps.len <= first) return "";
    const al = b.al();
    var names: []const u8 = "";
    for p in ps[first..] {
        if (p.name.len == 0) return "";
        const text: Fn(ast.Span) []const u8 = |s| => b.x.c.span_text(.{ .unit = unit, .begin = s.begin, .end = s.end });
        const one = if (p.value) |v| fmt.alloc_print(al, $"{p.name} = {text(v.span)}") else p.name; // 有默认值的连着写：能不给
        names = if (names.len == 0) one else fmt.alloc_print(al, $"{names}, {one}");
    }
    var what = lacking(b, ps, unit, first, args, at_call);
    // now.format(a, "%Y-%m-%d")：format 是往 Writer 里写的那个，按自己的格式写成字是 to_text
    const wrong = at_call.data is .call c and c.callee.data is .field f and f.name == "format";
    if (what.len == 0 and wrong and args.len > 1 and param_kind(&ps[first]) == "Writer")
        what = "it's what '{x}' calls to write itself; a layout of your own goes to 'to_text': 't.to_text(a, \"yyyy-MM-dd HH:mm\")'";
    if (what.len == 0 and args.len > ps.len - first) what = limited_twin(b, at_call);
    return fmt.alloc_print(
        al, $": its parameters are ({names}){if (what.len == 0) "" else "; "}{what}{c_twin(b, unit, at_call)}"
    );
}

// 去掉前缀以后撞名的 C 函数（lua_newstate 叫 newstate，luaL_newstate 就叫全名）：个数不对多半想的是另一个
fn c_twin(b: *Body, unit: u32, at_call: *const ast.Node) []const u8 {
    const w = b.x.c.w;
    if (at_call.data != .call or at_call.data.call.callee.data != .field) return "";
    if (!w.prog.units.items[unit].is_c) return "";
    const name = at_call.data.call.callee.data.field.name;
    for *s in w.mods[unit].symbols.items {
        if (s.name.len > name.len + 1 and s.name.ends_with(name) and s.name[s.name.len - name.len - 1] == '_')
            return fmt.alloc_print(
                b.al(), $" ('{s.name}' is another function: both would be '{name}' without their prefixes)"
            );
    }
    return "";
}

// 少的多半是哪个、写什么；说不准的是空的
fn lacking(
    b: *Body,
    ps0: []const ast.Param,
    unit: u32,
    first: usize,
    args0: []*ast.Node,
    at_call: *ast.Node
) []const u8 {
    const al = b.al();
    // json.parse(Note, text)：头一个是类型、已经写对了，少的在它后面
    const typed = is_type_kw(ps0[first].ty) and ps0.len > first + 1 and args0.len != 0 and names_type(b, args0[0]);
    const ps = ps0[first + (if (typed) 1 else 0) ..];
    const args = if (typed) args0[1..] else args0;
    const got = args.len;
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    const kind = param_kind(&ps[0]);
    const next_kind = if (ps.len > 1) param_kind(&ps[1]) else "";
    const seen = if (mem_allocator(b.x.c.w)) |at| allocator_for(b, at_call, at) else null;
    const any_alloc = seen ?? "mem.c_allocator()";

    // thread.spawn(f, .{ … })：分配器和选项两个都没写
    if (kind == "Allocator" and next_kind.ends_with("Options") and got != 0 and args[0].data != .anon_init
            and args[0].data != .typed_init and n_text(b, args[0].span) != (seen ?? "")) {
        const given = fmt.alloc_print(al, $"{n_text(b, args[0].span)}{if (got == 1) "" else ", …"}");
        return fmt.alloc_print(
            al,
            $"'{ps[0].name}' is where its memory comes from and '{ps[1].name}' can be '.{{}}': '({any_alloc}, .{{}}, {given})'"
        );
    }
    // io.read_file(a, path)、process.run(a, …)：少的是最前面那个 Io；它后面的分配器也没写的一次说全
    const has_io = kind == "Io" and got > 0 and gives_io(b, args[0]);
    if (kind == "Io" and !has_io and got < needed) {
        const how = io_for(b, at_call) ?? "io.current()"; // 在事件循环里是那个循环，别处就是等着：哪儿都对
        if (next_kind != "Allocator" or got + 2 != needed)
            return fmt.alloc_print(al, $"'{ps[0].name}' says how it waits: pass '{how}' first");
        return fmt.alloc_print(
            al,
            $"'{ps[0].name}' says how it waits and '{ps[1].name}' is where its memory comes from: '({how}, {any_alloc}, …)'"
        );
    }
    // m.put(k, v)、m.deinit()、io.read_file(io.blocking(), path)：少的是分配器。已经给了的
    //（path.join(a, .{ x, y }) 把两段写成了一列）不说
    const at: usize = if (has_io) 1 else 0;
    if (got + 1 == needed and (if (has_io) next_kind else kind) == "Allocator"
            and !(got > at and gives_allocator(b, args[at], seen))) {
        if (seen == null) return fmt.alloc_print(
            al,
            $"'{ps[at].name}' is where its memory comes from: {if (b.func != null and b.func.test_decl != null) "'testing.allocator()' in a test, it finds leaks (import std.core.testing)" else "'mem.c_allocator()' in a small program (import std.core.mem)"}"
        );
        const before = |on: bool, n: *ast.Node| => if (on) fmt.alloc_print(al, $"{n_text(b, n.span)}, ") else "";
        const lead = if (args0.len == 0) ""
            else fmt.alloc_print(al, $"{before(typed, args0[0])}{if (has_io) before(true, args[0]) else ""}");
        return fmt.alloc_print(
            al,
            $"it doesn't keep the allocator, pass one {if (has_io or typed) "after it" else "first"}: '{lead}{seen}{if (needed == 1) "" else ", …"}'"
        );
    }
    if (missing_type(b, ps, args)) |x| return fmt.alloc_print(
        al,
        $"'{ps[1].name}' is the type of an element, write it after the allocator: '({n_text(b, args[0].span)}, {x.text}, …)'"
    );
    if (is_type_kw(ps[0].ty) and got + 1 == needed) { // rng.range(1, 30)
        const t = if (leading_type(b, ps, args)) |x| tname(b, x) else "u32";
        const rest = if (needed == 1) "" else fmt.alloc_print(al, $", {in_order(b, args) ?? "…"}");
        return fmt.alloc_print(al, $"'{ps[0].name}' is a type, write it first: '({t}{rest})'");
    }
    // hex.encode(id)：少的是往哪里写
    const shape = if (ps[0].ty) |t| b.x.c.span_text(.{ .unit, .begin = t.span.begin, .end = t.span.end }) else "";
    if (got + 1 == needed and got != 0 and shape == "[]u8" and ps[0].name in .{ "out", "buf", "to", "into", "dst" }) {
        const given = glimpse_type(b, args[0]);
        if (given == null or tname(b, given) != "[]u8") return fmt.alloc_print(
            al,
            $"'{ps[0].name}' is where it's written, a buffer of your own that's big enough: 'var {ps[0].name}: [N]u8 = undefined;', then '(&{ps[0].name}, {in_order(b, args) ?? "…"})'"
        );
    }
    return if (got < needed) choices(b, &ps[got], unit) else "";
}

// 实参多给了：同一个模块里有没有名字接着往下写、正好收这么多个的（s.index_of(x, from) → index_of_from）。没有是空的
fn longer_one(b: *Body, func: *const hir.Function, first: usize, got: usize) []const u8 {
    if (func.unit as usize >= b.x.c.w.mods.len) return "";
    const m = &b.x.c.w.mods[func.unit];
    for tail in [_][]const u8{ "_from", "_at", "_after", "_with", "_in", "_n" } {
        const name = fmt.alloc_print(b.al(), $"{func.decl.name}{tail}");
        const s = exports(m, name) ?? continue;
        const d = s.decl ?? continue;
        if (s.kind != .fn_ or d.data != .fn_decl) continue;
        const ps = d.data.fn_decl.params;
        if (ps.len != got + first) continue;
        var names: []const u8 = "";
        for p in ps[first..] { names = if (names.len == 0) p.name else fmt.alloc_print(b.al(), $"{names}, {p.name}"); }
        return fmt.alloc_print(b.al(), $"; '{name}' takes ({names})");
    }
    if (func.decl.name == "find" and got == 2 and exports(m, "index_of_from") != null) // s.find("x", from)：别的语言找一段文本的写法
        return "; plain text is looked for with 'index_of_from(needle, from)'";
    return "";
}

// xs.index_of(|x| => x.id == 3)、xs.contains(|x| …)、xs.count(|x| …)：这几个找的是一个值，按条件找的是另外几个。说了是 true
fn value_wanted(b: *Body, n: *ast.Node, name: []const u8, c: ast.Call) bool {
    if (c.args.len != 1 or c.args[0].data != .lambda or name not in .{ "index_of", "contains", "count" }) return false;
    const f = if (c.callee.data is .field x) x else return false;
    const args = c.args;
    const xs = n_text(b, f.base.span);
    const test = n_text(b, args[0].span);
    const al = b.al();
    const new = switch (name) {
        "index_of" => fmt.alloc_print(al, $"{xs}.index_where({test})"),
        "contains" => fmt.alloc_print(al, $"{xs}.any({test})"),
        else => fmt.alloc_print(al, $"{xs}.count_where({test})"),
    };
    rep(b, "S002", args[0].span, $"'{name}' looks for one value; the ones that fit a test: '{new}'");
    if (!new.contains("\n")) fix(b, fmt.alloc_print(al, $"write '{new}'"), n.span, new);
    _ = lambda_untyped(b, args[0], args[0].data.lambda);
    return true;
}

// path.join(a, &.{ x, y })（Zig）、path.join(a, x, y, z)（Go、Python、Node）：join 接两段，好几段的是 join_all。说了是 true
fn several_paths(b: *Body, n: *ast.Node, func: *const hir.Function, args: []*ast.Node) bool {
    if (func.decl.name != "join" or args.len < 2 or func.unit as usize >= b.x.c.w.mods.len) return false;
    if (b.x.c.w.mods[func.unit].src().prefix != "std.io.path" or n.data != .call) return false;
    const f = if (n.data.call.callee.data is .field x) x else return false;
    const al = b.al();
    const list = if (args.len == 2) args[1] else null;
    const inner = if (list) |x| (if (x.data is .unary u) u.operand else x) else null;
    const items: []const ast.InitItem = if (inner) |x| (switch (x.data) {
        .anon_init => |xs| xs, .typed_init => |t| t.items, else => return false
    }) else &.{};
    var parts: []const u8 = "";
    var many: usize = 0;
    const add: Fn(*const ast.Node) void = |x| => {
        parts = fmt.alloc_print(al, $"{parts}{if (many == 0) "" else ", "}{n_text(b, x.span)}");
        many += 1;
    };
    for it in items { add(it.value); }
    if (list == null) for x in args[1..] { add(x); };
    const at = n_text(b, f.base.span);
    const own = n_text(b, args[0].span);
    const new = if (many == 2) fmt.alloc_print(al, $"{at}.join({own}, {parts})")
        else fmt.alloc_print(al, $"{at}.join_all({own}, &.{{ {parts} }})");
    rep(b, "S010", n.span, $"'join' puts two parts together, 'join_all' a list of them: '{new}'");
    fix(b, fmt.alloc_print(al, $"write '{new}'"), n.span, new);
    for x in args { skip_expr(b, x); }
    return true;
}

// 第 k 个参数收到的实参 a。整个的类型不对时附一句是哪个参数：光说“要 u32、给了 bool”，几个参数的数不清是哪个
fn argument(b: *Body, a: *ast.Node, pt: *Type, func: *const hir.Function, k: usize, last: bool = false) *hir.Expr {
    const w = b.x.c.w;
    const mark = w.diags.items.len;
    const e = expr(b, a, pt);
    if (w.diags.items.len != mark + 1 or k >= func.decl.params.len) return e;
    const d = &w.diags.items[mark];
    const p = &func.decl.params[k];
    if (d.code != "S002" or d.span.begin != a.span.begin or d.span.end != a.span.end or p.name.len == 0) return e;
    // math.degrees(x)，x 是 f64：模块里直接的名字是 f32 的那一份
    const shown = types.brief(b.al(), func.display);
    const wide = if (shown.starts_with("Math(f32).") and d.message.contains("f64"))
        fmt.alloc_print(b.al(), $" (math's own names are the f32 ones; for f64 it's 'math.F64.{func.decl.name}')")
        else "";
    b.x.c.note(
        .{ .unit = func.unit, .begin = p.span.begin, .end = p.span.end },
        fmt.alloc_print(b.al(), $"it's for the parameter '{p.name}' of '{shown}'{wide}")
    );
    if (last) skipped_defaults(b, a, func, k);
    // s.index_of(c)，c 是一个字节：有按字节的那份就说它，没有的写成一个字节长的一段
    if (types.is_string(pt) and d.message.ends_with("found u8") and func.unit as usize < w.mods.len) {
        const byte = fmt.alloc_print(b.al(), $"{func.decl.name}_byte");
        const c = n_text(b, a.span);
        const own = exports(&w.mods[func.unit], byte) != null;
        b.x.c.note(d.span, if (own) fmt.alloc_print(b.al(), $"one byte: '{byte}({c})'")
            else fmt.alloc_print(b.al(), $"one byte as a piece of text: '&.{{{c}}}'"));
        if (!own) b.x.c.fix("pass it as a piece of text", d.span, fmt.alloc_print(b.al(), $"&.{{{c}}}"));
    }
    return e;
}

// col.decimal(12, 2)，头一个参数要的是类型：说是哪个参数、整个该怎么给
fn type_first(b: *Body, f: *const ast.FnDecl, i: usize, unit: u32) void {
    var all: []const u8 = "";
    for p in f.params {
        if (p.name == "self") continue;
        const word = if (is_type_kw(p.ty)) fmt.alloc_print(b.al(), $"{p.name}: type") else p.name;
        all = fmt.alloc_print(b.al(), $"{all}{if (all.len == 0) "" else ", "}{word}");
    }
    b.x.c.w.note(
        .{ .unit, .begin = f.params[i].span.begin, .end = f.params[i].span.end },
        fmt.alloc_print(b.al(), $"'{f.params[i].name}' in '{f.name}({all})' is a type, like u32 or d128")
    );
}

// req.respond(200, "ok")：最后一个实参落在有默认值的参数上、类型不对，后面某个参数正好收它——没有按名字给的写法，
// 前面几个的默认值要写出来
fn skipped_defaults(b: *Body, a: *ast.Node, func: *const hir.Function, k: usize) void {
    const ps = func.decl.params;
    const types_of = (func.ty ?? return).data.function.params;
    if (ps[k].value == null or types_of.len != ps.len) return;
    const reported = b.x.c.w.last;
    const got = glimpse_type(b, a) ?? return;
    b.x.c.w.last = reported; // 附注、改法还是给刚报的那条
    var text: []const u8 = "";
    for j in [k..ps.len) {
        const want = types_of[j];
        if (j > k and (want == got or types.can_requalify(got, want))) {
            const new = fmt.alloc_print(b.al(), $"{text}{n_text(b, a.span)}");
            b.x.c.note(
                b.at(a.span),
                fmt.alloc_print(b.al(), $"it fits '{ps[j].name}', further on: write the defaults before it, '{new}'")
            );
            b.x.c.fix("write the defaults before it", b.at(a.span), new);
            return;
        }
        const own = ps[j].value ?? return;
        text = fmt.alloc_print(b.al(), $"{text}{b.x.c.w.mods[func.unit].src().text[own.span.begin..own.span.end]}, ");
    }
}

// q.any(|x| => …)、q.sum(|x| => x.n)（EF、别的 ORM 的写法），而 q 是一步步接下去的查询（有 where 和 select）：
// 条件、取哪一列在这里自己占一步：q.where(…).any()、q.select(…).sum()。不是的给 null
fn step_before(b: *Body, n: *ast.Node, t0: *Type, args: []*ast.Node) ?[]const u8 {
    if (args.len != 1 or args[0].data != .lambda or n.data != .call) return null;
    const f = if (n.data.call.callee.data is .field x) x else return null;
    const test = f.name in .{ "any", "count", "first", "single", "to_list", "exists" };
    if (!test and !(f.name in .{ "sum", "avg", "min", "max" })) return null;
    if (!query_chain.is_query_type(b, t0)) return null;
    return fmt.alloc_print(
        b.al(),
        $"{n_text(b, f.base.span)}.{if (test) "where" else "select"}({n_text(b, args[0].span)}).{f.name}()"
    );
}

// 调一个定了签名的函数：实参落到参数的类型上，少给的尾巴上的参数用默认值（在调用处补上），extern fn 的 ... 照 C 的默认提升
fn call_fn(
    b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, args: []*ast.Node, first: usize
) *hir.Expr {
    const sig = func.ty ?? return error_expr(b, n.span);
    note_first_call(b, func, n.span);
    const params = sig.data.function.params;
    // 编译期的参数、类型参数的函数按泛型调（generic_call 造实例）；走到这里的是经值、经接口这类拿不到实参的调法
    var ct_param = func.comptime_only;
    for p in func.decl.params { ct_param = ct_param or p.is_comptime or is_type_kw(p.ty); }
    if (ct_param) {
        rep(
            b, "S005", n.span,
            $"'{types.brief(b.al(), func.display)}' takes compile-time arguments: call it by its name ('{func.decl.name}(…)'), not through a value"
        );
        for x in args { skip_expr(b, x); }
        return error_expr(b, n.span);
    }
    const want = params.len - first;
    // 类型自己那份没写默认值、接口里写了：在接口管着的地方（where T: Shape 里、默认实现里、Shape.area(&x)）照接口的
    const lent = if (first == 1 and args.len < want) ifaces_method(b, func) else null;
    b.through = null; // 只管这一个调用，不管实参里的
    const given: Fn(usize) bool = |i| => i < func.decl.params.len and func.decl.params[i].value != null
        or (if (lent) |m| i < m.decl.params.len and m.decl.params[i].value != null else false);
    var need = want;
    while (need > 0 and given(need + first - 1)) need -= 1;
    const bad_count = (args.len > want and !func.variadic) or args.len < need;
    if (!bad_count and first < func.decl.params.len) if (lead_missing(b, n, func.decl.params[first..], args)) |x| {
        if (x.plain) { // Watcher.init(a, "dir", .{ … })：尾巴上有默认值，个数碰巧对得上
            rep(b, "S010", n.span, $"'{types.brief(b.al(), func.display)}': {x.why}");
            doc_note(b, func.decl, func.unit);
            _ = offer_lead(b, n, func, args, first);
            skip_args(b, args, &.{});
            return error_expr(b, n.span);
        }
    };
    if (bad_count) {
        if (several_paths(b, n, func, args)) return error_expr(b, n.span);
        if (want == 0 and args.len == 1 and n.data == .call and names_type(b, args[0])) { // r.float(f32)（Zig）：给的是哪种数写在后面
            const ret = sig.data.function.ret;
            const t = as_type_name(b.ctx(), args[0]);
            if (t != null and t.is_numeric() and ret.is_numeric()) {
                const callee = n_text(b, n.data.call.callee.span);
                const new = if (t == ret) fmt.alloc_print(b.al(), $"{callee}()")
                    else fmt.alloc_print(b.al(), $"({callee}() as {tname(b, t)})");
                rep(b, "S010", n.span, $"'{func.decl.name}' takes no type, it gives {tname(b, ret)}: write '{new}'");
                fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
                return error_expr(b, n.span);
            }
        }
        const moved = if (self_arg) |x| step_before(b, n, x.ty, args) else null;
        const range = if (func.variadic) fmt.alloc_print(b.al(), $"{want} or more argument{if (want == 1) "" else "s"}")
            else how_many(b, func.decl.params, first);
        rep(
            b, "S010", n.span,
            $"'{types.brief(b.al(), func.display)}' takes {range}, got {args.len}{param_names(b, func.decl.params, func.unit, first, args, n)}{if (moved) |x| fmt.alloc_print(b.al(), $": it goes in a step of its own, '{x}'") else if (args.len > want) longer_one(b, func, first, args.len) else ""}"
        );
        if (moved) |x| fix(b, "give it a step of its own", n.span, x);
        doc_note(b, func.decl, func.unit);
        offer_allocator(b, n, func, args, first, want);
        get_or(b, n, func, args, want);
        memory_order_fix(b, n, func.decl.params[#min(first, func.decl.params.len)..], func.unit, args.len);
        reduce_to_fold(b, n, func, args);
        skip_args(b, args, params[first..]);
        return error_expr(b, n.span);
    }
    var out = List(*hir.Expr).init(b.al());
    if (self_arg != null) out.push(self_arg);
    for a, i in args, [0..) {
        if (first + i >= params.len) { // extern fn 的 ... 部分
            out.push(c_vararg(b, a));
            continue;
        }
        out.push(argument(b, a, params[first + i], func, first + i, i + 1 == args.len));
    }
    for i in [first + args.len .. params.len) {
        const own = i < func.decl.params.len and func.decl.params[i].value != null;
        const d = if (own or lent == null) call_default(b, func, i, i, n.span)
            else method_default(b, lent, i, params[i], n.span);
        if (d == null) return error_expr(b, n.span); // 默认值报过错
        out.push(d);
    }
    if (func.runs_later) loop_captures(b, n, func, out.items, args);
    regions.shared_between_threads(b, func, out.items, n.span);
    return ct_only_result(
        b,
        keeps_queries(
            b,
            mk(b, sig.data.function.ret, n.span, .{ .call = .{
                .callee = func,
                .args = given_away(func, out.to_owned_slice())
            } })
        ),
        n.span
    );
}

// 返回只在编译期有的类型（type、含 type 字段的结构体、#fields 的项……）的函数不生成机器码：运行时的代码里调它，
// 这一次调用就在编译期算（同写了 comptime f(…)），算不了报错——不然生成的代码引用一个不存在的函数
fn ct_only_result(b: *Body, e: *hir.Expr, at: ast.Span) *hir.Expr {
    if (!types.comptime_only(e.ty) or at_compile_time(b)) return e;
    return ct_eval(b, e, b.at(at), false) ?? error_expr(b, at);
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
    if (t.data == .bool_)
        return mk(b, tt.int_t(32, true, false), n.span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
    if (t.data == .float)
        return if (t.data.float.widens_to(.f64) and t.data.float != .f64) mk(b, tt.f64_t(), n.span, .{ .cast = .{
            .kind = .float_resize,
            .value = e
        } })
            else e;
    const it: ?*Type = if (t.is_int()) t else if (t.data == .enum_) t.data.enum_.tag else null;
    if (it != null) {
        const bits = it.data.int.bits;
        if (bits < 32)
            return mk(b, tt.int_t(32, it.data.int.is_signed, false), n.span, .{ .cast = .{
                .kind = .int_resize,
                .value = e
            } });
        if (bits == 32 or bits == 64) return e;
    }
    if (t.data == .pointer or (t.data == .optional and t.data.optional.data == .pointer)) return e;
    if (types.is_string(t)) { // "…" 给 %s：字面量本来就以 0 结尾，传它的指针
        if (e.data == .str)
            return mk(b, tt.pointer(tt.u8_t(), true, true, false), n.span, .{ .cast = .{
                .kind = .slice_ptr,
                .value = e
            } });
        rep(
            b, "S002", n.span,
            $"a slice can't go through '...'; pass a 0-terminated pointer (a string literal, or 'mem.dupe_z(a, s)')"
        );
        return error_expr(b, n.span);
    }
    rep(b, "S002", n.span, $"only numbers and pointers go through a C function's '...', found {tname(b, t)}");
    return error_expr(b, n.span);
}

// 调用处补上没写的参数（syntax.md 第 4 节）：#src() 给调用处的位置和调用方的函数（同 C# 的 CallerLineNumber），
// 别的是签名里查好的；ri 是运行时参数的下标、di 是声明里的下标
fn call_default(b: *Body, func: *hir.Function, ri: usize, di: usize, at: ast.Span) ?*hir.Expr {
    const dv = func.decl.params[di].value ?? return null;
    if (is_src_call(dv)) return src_value(b, at);
    if (ri >= func.defaults.len) return null;
    if (func.defaults[ri] == null and func.env != null and dv.data == .lambda) {
        const w = b.x.c.w;
        const x = Ctx{ .c = &w.mods[func.unit], .owner = func.owner, .env = func.env, .self_t = func.self_t };
        const errors = w.errors;
        func.defaults[ri] = param_default(x, func.ty.!.data.function.params[ri], dv);
        if (w.errors != errors)
            w.note(
                b.at(at),
                fmt.alloc_print(b.al(), $"'{func.decl.params[di].name}' isn't given here, so its default is used")
            );
    }
    return func.defaults[ri];
}

// ---------------------------------------------------------------- 泛型函数的调用和实例（syntax.md 第 12 节）

// $T 这些推断变量（按第一次出现的先后）
pub fn infer_vars(n0: ?*ast.Node, out: *RawList([]const u8), a: mem.Allocator) void {
    const n = n0 ?? return;
    switch (n.data) {
        .infer_type => |name| {
            if (!out.items.contains(name)) out.push(a, name);
        },
        .ptr_type => |p| infer_vars(p.elem, out, a),
        .slice_type => |s| infer_vars(s.elem, out, a),
        .array_type => |x| {
            infer_vars(x.len, out, a);
            infer_vars(x.elem, out, a);
        },
        .optional_type, .error_union_type => |e| infer_vars(e, out, a),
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

// 类型模式里构造器的名字：RawList($T)、*RawList($T) → RawList
fn constructor_name(n: *ast.Node) ?[]const u8 {
    return switch (n.data) {
        .ptr_type => |p| constructor_name(p.elem),
        .call => |c| switch (c.callee.data) {
            .ident => |name| name,
            .field => |f| f.name,
            else => null,
        },
        else => null,
    };
}

// 推断出来的个数（[$N]T 的 N）：编译期的 usize
fn bind_count(b: *Body, name: []const u8, n: i128, env: *hir.Env, vars: []const []const u8) void {
    if (vars.contains(name) and !env.contains(name))
        env.put(b.al(), name, .{ .int = .{ .v = n, .ty = b.tt().usize_t() } });
}

// 参数是 [$N]T、*const [$N]T，实参直接写 .{ … }、&.{ … }：T 是知道的，个数数得出来——先把 N 绑上，字面量就能照参数的类型查，
// 里面的元素不用各自写类型（mirrored(&.{ .{ 0, 1 }, .{ 2, 3 } })）
fn count_literal(b: *Body, pat0: ?*ast.Node, a0: *ast.Node, env: *hir.Env, vars: []const []const u8) bool {
    var pat = pat0 ?? return false;
    var a = a0;
    if (pat.data is .ptr_type p and a.data is .unary u) {
        if (p.many or u.op != .amp) return false;
        pat = p.elem;
        a = u.operand;
    }
    if (pat.data != .array_type or a.data != .anon_init) return false;
    const x = pat.data.array_type;
    if (x.len.data != .infer_type or has_infer(x.elem)) return false;
    for it in a.data.anon_init {
        if (it.name.len != 0 or it.spread) return false;
    }
    const name = x.len.data.infer_type;
    if (env.contains(name)) return false; // 前面的实参定过了：照那个长度查，对不上在那里报
    bind_count(b, name, a.data.anon_init.len as i128, env, vars);
    return true;
}

// 推断：参数的类型模式（$T、*T、[]T、?T、[N]T、RawList($T)、Fn(A) $R、#Vector($N, $T)、#Matrix($R, $C, $T)）对上实参的类型，绑还没绑的推断变量
pub fn infer(b: *Body, pat0: ?*ast.Node, t: *Type, env: *hir.Env, vars: []const []const u8) void {
    const pat = pat0 ?? return;
    if (is_err(t) or t.is_untyped()) return;
    switch (pat.data) {
        .infer_type, .ident => {
            const name = if (pat.data == .infer_type) pat.data.infer_type else pat.data.ident;
            if (vars.contains(name) and !env.contains(name)) env.put(b.al(), name, .{ .ty = t });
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
            if (t.data != .array) return;
            if (x.len.data == .infer_type) bind_count(b, x.len.data.infer_type, t.data.array.len as i128, env, vars);
            infer(b, x.elem, t.data.array.elem, env, vars);
        },
        // !$T 对上不会失败的（f: Fn() !$T 给了 || => 3）：值自己就是 T
        .error_union_type => |e| infer(b, e, if (t.data == .error_union) t.data.error_union.payload else t, env, vars),
        .optional_type => |e| infer(b, e, if (t.data == .optional) t.data.optional else t, env, vars),
        .fn_type => |ft| { // Fn(A) $R 对上 Fn(i32) u8：参数、结果按位置；*fn 的变量也是（经 .ptr_type 到这里的是函数类型，当 Fn 用的还带着指针）
            const f = if (t.data is .pointer x) x.elem else t;
            const sig = switch (f.data) {
                .closure => |x| x.data.function,
                .function => |x| x,
                else => return,
            };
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
                bind_count(b, arg.data.infer_type, lens[i] as i128, env, vars);
            }
            infer(b, c.args[dims], v.elem, env, vars);
        },
        .call => |c| { // RawList($T)：实参是同一个构造器的实例，按位置对它的绑定
            const nd = t.named() ?? return;
            const params = if (nd.ctor) |x| x.params else if (nd.maker) |x| x.params else return;
            const te = nd.env ?? return;
            for a, i in c.args, [0..) {
                if (i >= params.len) break;
                const v = te.get(params[i].name) ?? continue;
                if (v == .ty) {
                    infer(b, a, v.ty, env, vars);
                } else if (a.data == .infer_type) { // Mat($R, $C)：个数这类值照样绑
                    const name = a.data.infer_type;
                    if (vars.contains(name) and !env.contains(name)) env.put(b.al(), name, v);
                }
            }
        },
        else => {},
    }
}

// 泛型函数的调用：实参在这里查（字面量不落地、.{ … } 和 lambda 等实例的参数类型定了再查），推断和实例在模板所在的模块里；
// owner 是泛型方法所在的类型，self_arg 是 x.f() 的 x
fn generic_call(
    b: *Body, n: *ast.Node, f: *ast.FnDecl, unit: u32, owner: ?*Type, c: ast.Call, self_arg: ?*hir.Expr
) *hir.Expr {
    const w = b.x.c.w;
    if (w.opts.index != null) { // LSP：当值传给 $F 的函数（thread.spawn(…, serve, …)）绑进实例、实参不留在 HIR 里：名字暂定登记
        const was_t = code_index.set_tentative(b.x.c, true);
        for arg in c.args {
            if (arg.data == .ident or arg.data == .field) code_index.index_callee(b, arg);
        }
        // 被调的名字也先暂定登记到声明上：下面哪一步走不下去（占位实例里编译期的实参算不出）名字照样着色、点得动
        switch (c.callee.data) {
            .ident => code_index.index_generic_use(b.x.c, b.at(c.callee.span), f, unit, owner != null),
            .field => |fl| code_index.index_generic_use(b.x.c, b.at(fl.name_span), f, unit, owner != null),
            else => {},
        }
        _ = code_index.set_tentative(b.x.c, was_t);
    }
    const first: usize = if (self_arg != null) 1 else 0;
    if (first == 1 and owner == null and value_wanted(b, n, f.name, c)) return error_expr(b, n.span);
    if (c.args.len + first > f.params.len) {
        const other = taking(b, &w.mods[unit], owner, f.name, c.args.len + first);
        const more = if (other) |x| fmt.alloc_print(b.al(), $"; the one that takes them is '{x}'")
            else sum_of_each(b, c.args, n);
        rep(b, "S010", n.span, $"'{f.name}' takes {how_many(b, f.params, first)}, got {c.args.len}{more}");
        doc_note(b, f, unit);
        if (other) |x| if (c.callee.data is .field callee)
            b.x.c.fix(fmt.alloc_print(b.al(), $"change to '{x}'"), b.at(callee.name_span), x);
        return call_failed(b, n, c);
    }
    for p in f.params[#min(c.args.len + first, f.params.len)..] { // 少写了（没有默认值的）：不等到推不出类型再说
        if (p.value != null) continue;
        const other = if (f.name == "join") taking(b, &w.mods[unit], owner, f.name, c.args.len + first) else null; // 一串文字接起来：join_text
        const names = if (other) |x| fmt.alloc_print(b.al(), $"; the one that puts texts together is '{x}'")
            else param_names(b, f.params, unit, first, c.args, n);
        const lead = leading_type(b, f.params[first..], c.args);
        const lacks = missing_type(b, f.params[first..], c.args); // 它要试查实参，得在报之前（改法挂在刚报的那条上）
        rep(b, "S010", n.span, $"'{f.name}' takes {how_many(b, f.params, first)}, got {c.args.len}{names}");
        doc_note(b, f, unit);
        if (lacks) |x| if (x.known)
            fix(b, fmt.alloc_print(b.al(), $"write the type '{x.text}'"), x.at, fmt.alloc_print(b.al(), $", {x.text}"));
        memory_order_fix(b, n, f.params[first..], unit, c.args.len);
        if (lead) |x| {
            const at = c.args[0].span.begin;
            const ty = tname(b, x);
            fix(
                b,
                fmt.alloc_print(b.al(), $"write the type '{ty}'"),
                .{ .begin = at, .end = at },
                fmt.alloc_print(b.al(), $"{ty}, ")
            );
        }
        if (other) |x|
            if (c.callee.data is .field callee) fix(
                b, fmt.alloc_print(b.al(), $"change to '{x}'"), callee.name_span, x
            );
        return call_failed(b, n, c);
    }
    const m = &w.mods[unit];
    if (f.name == "create"
            and c.args.len == 2
            and c.args[1].data is .typed_init l
            and m.src().prefix == "std.core.mem") {
        // mem.create(a, Node{ … })：要的是装着这个值的一个，叫 new
        rep(
            b, "S018", n.span,
            $"'create' takes just the type and leaves it unfilled; one that holds this value is 'mem.new(a, {n_text(b, l.ty.span)}{{ … }})'"
        );
        const at = if (c.callee.data is .field fl) fl.name_span else c.callee.span;
        fix(b, "change to 'new'", at, "new");
        _ = check(b, c.args[1], null);
        return error_expr(b, n.span);
    }
    // 模板的绑定：所在类型实例的，加上前面已经给了的类型参数、编译期参数（mem.dupe(a, []const u8, &.{ x })：xs 的类型 []const T 知道了，
    // &.{ … } 照它查）
    const tpl_env = mem.create(b.al(), hir.Env);
    tpl_env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            tpl_env.add(b.al(), te);
        }
    }
    const tpl = Ctx{ .c = m, .owner, .env = tpl_env };
    const np = f.params.len;
    const checked = mem.alloc(b.al(), ?*hir.Expr, np);
    const fixed = mem.alloc(b.al(), ?hir.Value, np);
    const lams = mem.alloc(b.al(), ?*ast.Node, np); // lambda 实参：推 Fn(T) $R 的 $R 时试查它的体
    const recheck = mem.alloc(b.al(), bool, np); // 只拿来推断、实例定了再照参数的类型重新查的实参
    for i in [0..np) {
        checked[i] = null;
        fixed[i] = null;
        lams[i] = null;
        recheck[i] = false;
    }
    if (self_arg) |s| {
        if (f.params[0].is_comptime) { // comptime self：接收者要编译期就知道，值定了哪个实例（query.table("t").fields(.{ … }) 这种给出类型的）
            const at = if (c.callee.data == .field) c.callee.data.field.base.span else n.span;
            fixed[0] = comptime_value(b, ct_value(b, s), at) ?? {
                rep(b, "S028", at, $"'{f.name}' takes 'comptime self', so this must be known when compiling");
                return call_failed(b, n, c);
            };
            tpl_env.put(b.al(), f.params[0].name, fixed[0].!);
        } else {
            checked[0] = s;
        }
    }
    var vars: RawList([]const u8) = .{};
    defer vars.deinit(b.al());
    for p in f.params { infer_vars(p.ty, &vars, b.al()); }
    var known: usize = 0; // 前几个实参的类型对过了：能推出来的 $T 在 tpl_env 里
    for a, k in c.args, [0..) {
        const i = k + first;
        const p = f.params[i];
        if (is_type_kw(p.ty)) {
            const errors = w.errors;
            fixed[i] = .{ .ty = resolve_type(b.ctx(), a) };
            if (w.errors != errors) type_first(b, f, i, m.unit);
            tpl_env.put(b.al(), p.name, fixed[i].!);
            continue;
        }
        if (a.data == .lambda) lams[i] = a;
        // 参数的类型不靠这个实参推断（copy(dest: []$T, src: []const T) 的 src：T 由前面的实参定了）：照它查实参（&.{ 1, 2 }、.{ … }、
        // .red、null 要它落地）；类型里用到还不知道的编译期参数、解析不了时不给（报的错退回去）
        var want: ?*Type = null;
        const counted = !p.is_comptime and count_literal(b, p.ty, a, tpl_env, vars.items);
        if ((!has_infer(p.ty) or counted) and (p.is_comptime or a.data != .lambda)) {
            while (known < i) : (known += 1) {
                if (checked[known]) |e| infer(b, f.params[known].ty, e.ty, tpl_env, vars.items);
            }
            const mark = w.mark();
            const t = resolve_type(tpl, p.ty);
            if (w.errors != mark.errors or is_err(t)) w.rewind(mark) else want = t;
        }
        if (p.is_comptime) {
            if (want == null and a.data == .lambda) { // comptime f: Fn(T) $R：T 前面推出来了，$R 从体来
                while (known < i) : (known += 1) {
                    if (checked[known]) |e| infer(b, f.params[known].ty, e.ty, tpl_env, vars.items);
                }
                if (!infer_result(b, tpl, p.ty, a, tpl_env, vars.items)) return call_failed(b, n, c);
                const mark = w.mark();
                const t = resolve_type(tpl, p.ty);
                if (w.errors != mark.errors or is_err(t)) w.rewind(mark) else want = t;
            }
            const v = coerce(b, check(b, a, want), want); // 写错类型的（要函数，给了 0）在这里就报，不带进实例
            fixed[i] = comptime_arg(b, ct_value(b, v), a.span) ?? return call_failed(b, n, c);
            tpl_env.put(b.al(), p.name, fixed[i].!);
            continue;
        }
        if (want) |t| {
            checked[i] = check(b, a, t);
        } else if (a.data == .anon_init and p.attrs.len == 1 and p.attrs[0].args.len == 1) { // @like(T) sets: $S
            while (known < i) : (known += 1) { // T 是前面推出来的（f: $F, @like(F) args: $A）
                if (checked[known]) |e| infer(b, f.params[known].ty, e.ty, tpl_env, vars.items);
            }
            const mark = w.mark();
            const t = resolve_type(tpl, p.attrs[0].args[0]);
            if (is_err(t)) { // 前面给的是没写参数类型的 lambda：F 还不知道，下面查到它时说
                if (w.errors != mark.errors) w.rewind(mark);
                checked[i] = check(b, a, null);
                continue;
            }
            named_ready(w, t);
            if (signature_of(t)) |sig| { // 函数的：元组按位置照它的参数
                const who = if (i > 0 and checked[i - 1] != null) b.x.c.span_text(checked[i - 1].!.span) else "";
                checked[i] = if (a.data.anon_init.len == 0) check(b, a, null) else like_params(b, a, sig.params, who);
                if (is_err(checked[i].!.ty)) return call_failed(b, n, c);
                continue;
            }
            if (t.data != .struct_) {
                rep(b, "S002", a.span, $"'@like' needs a struct or a function, found {tname(b, t)}");
                return call_failed(b, n, c);
            }
            checked[i] = anon_like(b, a, a.data.anon_init, t);
        } else if (a.data == .lambda and p.ty.!.data == .infer_type and lambda_types(b, a) != null) {
            checked[i] = check(b, a, null); // f: $F，参数的类型都写了的 lambda
        } else if ((a.data != .anon_init or p.ty.!.data == .infer_type)
                and (a.data != .enum_lit or p.ty.!.data == .infer_type)
                and a.data != .null_lit
                and a.data != .lambda) {
            const e = check(b, a, null); // 参数就是 $T 时 .{ … } 自己定类型（元组、编译器造的结构体），.名字 是枚举字面量
            checked[i] = e;
            // 具名函数交给函数类型的参数（less: *fn (*const T, *const T) bool）：没有期望的类型时它是 Fn，只拿来推断，
            // 实例定了再照参数的类型重新查（*fn 的就是它的地址）
            if (e.data == .make_closure and (a.data == .ident or a.data == .field) and p.ty.!.data != .infer_type)
                recheck[i] = true;
        }
    }
    // 没给的编译期参数：默认值照参数的类型在模板里算（模板所在的模块、带着前面的绑定和已经能从实参推出来的 $T：
    // `comptime n: usize = #size_of(T)`）；没有默认值的上面报过缺参数了
    if (c.args.len + first < np) {
        for p, i in f.params, [0..) {
            if (checked[i]) |e| infer(b, p.ty, e.ty, tpl_env, vars.items);
        }
    }
    for i in [c.args.len + first .. np) {
        const p = f.params[i];
        if (!p.is_comptime) continue;
        const pt = resolve_type(tpl, p.ty);
        if (is_err(pt)) return call_failed(b, n, c);
        const e = param_default(tpl, pt, p.value.!) ?? return call_failed(b, n, c);
        fixed[i] = comptime_arg(b, e, p.value.!.span) ?? return call_failed(b, n, c);
        tpl_env.put(b.al(), p.name, fixed[i].!);
    }
    // 没给的 args: $A = .{}（thread.spawn(a, .{}, f)）：$A 就是默认值的类型
    for i in [c.args.len + first .. np) {
        const p = f.params[i];
        const t = p.ty ?? continue;
        if (p.is_comptime or t.data != .infer_type or tpl_env.get(t.data.infer_type) != null) continue;
        checked[i] = param_default(tpl, null, p.value ?? continue) ?? return call_failed(b, n, c);
        if (is_err(checked[i].!.ty)) return call_failed(b, n, c);
    }
    const inst = fn_instance(b, m, f, owner, fixed, checked, lams, n.span) ?? return call_failed(b, n, c);
    const sig = inst.ty ?? return call_failed(b, n, c);
    if (sig.data.function.ret.data == .meta) {
        index_callee(b, c, inst); // 类型函数的调用（Item([]const u32)）：结果是类型、没有调用的 HIR，名字在这里登记
        return type_fn_result(b, inst, n.span);
    }
    if (wants_paste(b, inst)) {
        var pre = List(?*hir.Expr).init(b.al());
        defer pre.deinit();
        for p, i in f.params, [0..) {
            if (!compile_time_param(p)) pre.push(if (i < first or recheck[i]) null else checked[i]);
        }
        return paste_call(b, n, inst, self_arg, c, pre.items);
    }
    var args = List(*hir.Expr).init(b.al());
    var rt: usize = 0; // 实例里第几个运行时参数（编译期的不传）
    for p, i in f.params, [0..) {
        if (compile_time_param(p)) continue;
        const pt = sig.data.function.params[rt];
        if (checked[i] != null and !recheck[i]) {
            args.push(coerce(b, checked[i].!, pt));
        } else if (i >= first and i - first < c.args.len) {
            args.push(argument(b, c.args[i - first], pt, inst, i, i - first + 1 == c.args.len));
        } else {
            args.push(call_default(b, inst, rt, i, n.span) ?? return call_failed(b, n, c)); // 默认值报过错
        }
        rt += 1;
    }
    if (inst.runs_later) loop_captures(b, n, inst, args.items, c.args);
    regions.shared_between_threads(b, inst, args.items, n.span);
    if (args.items.len == 0) {
        if (constant_inline(b, inst)) |k| {
            index_callee(b, c, inst); // 折成常量：没有调用的 HIR
            return k;
        }
    }
    const made = mk(b, sig.data.function.ret, n.span, .{ .call = .{
        .callee = inst,
        .args = given_away(inst, args.to_owned_slice())
    } });
    if (f.name == "as_bytes") padding.check_call(b, made);
    return ct_only_result(b, keeps_queries(b, made), n.span);
}

// 编译期参数的值（实参或者默认值，已经折过；调了函数的交给解释器算）：整数、bool、字符串，或者由它们组成的常量结构体、数组（按渲染出的键分实例）；
// 不是的报 S019，报过错的给 null
fn comptime_arg(b: *Body, e: *hir.Expr, at: ast.Span) ?hir.Value {
    if (broken(e)) return null;
    const errors = b.x.c.w.errors;
    return comptime_value(b, e, at) ?? {
        if (b.x.c.w.errors > errors) return null; // 算的时候报过了（#compile_error、断言）
        if (first_captured(e)) |name| {
            rep(
                b, "S019", at,
                $"this lambda uses '{name}', which is only known when the program runs; a 'comptime' parameter takes one that uses just its own parameters and constants (without 'comptime' on the parameter, any lambda goes)"
            );
            return null;
        }
        rep(
            b, "S019", at,
            $"a comptime argument must be a compile-time integer, bool, string, or a struct / array built from them"
        );
        return null;
    };
}

// e 是抓了外层局部变量的 lambda：抓的第一个叫什么；不是就是 null
fn first_captured(e: *const hir.Expr) ?[]const u8 {
    return switch (e.data) {
        .stmt_expr => |x| first_captured(x.value ?? return null),
        .make_closure => |x| if (x.func.captured.len != 0) x.func.captured[0].name else null,
        else => null
    };
}

// 常量里有没有报过错的部分（.{ .a = .写错的名字 }：那个字段是错的，整个字面量的类型还是对的）。有的话不拿它造实例：
// 实例里编译期一用到那个字段，又会报一条和写错的地方不相干的错
fn broken(e: *const hir.Expr) bool {
    if (is_err(e.ty)) return true;
    switch (e.data) {
        .struct_init, .array_init => |xs| {
            for x in xs { if (broken(x)) return true; }
            return false;
        },
        .union_init => |u| return if (u.payload) |x| broken(x) else false,
        .opt_wrap, .const_slice => |x| return broken(x),
        .cast => |c| return broken(c.value),
        else => return false,
    }
}

// 编译期就知道的值 → 绑定；算不出来的是 null，不报错
fn comptime_value(b: *Body, e: *hir.Expr, at: ast.Span) ?hir.Value {
    if (plain_value(e)) |v| return v;
    // 调了函数的（构建链：query.table("t").columns(.camel)）：交给编译期的解释器算成常量（同 Zig 的 comptime 参数）
    const k = if (is_constant(e)) e else ct_eval(b, e, b.at(at), true) ?? return null;
    return if (is_constant(k) and has_key(k)) hir.Value{ .expr = k } else null;
}

// 整数、bool、字符串、类型的常量 → 绑定里的值；别的是 null
pub fn plain_value(e: *hir.Expr) ?hir.Value {
    return switch (e.data) {
        .int => |v| .{ .int = .{ .v = v as i128, .ty = e.ty } },
        .bool_ => |v| .{ .bool_ = v },
        // 枚举字面量：带着类型（$C 照它推），体里它是常量、能落到枚举上
        .str => |v| if (e.ty.data == .enum_literal) hir.Value{ .expr = e }
            else .{ .str = .{ .text = v, .at = e.span } },
        .type_value => |t| .{ .ty = t },
        else => null,
    };
}

// 体就是一句 return comptime …（cron.every("*/5 * * * *") 这种编译期解析的）：同标了 @inline(.always) 的，调用处就是那个常量
fn gives_comptime(fb: *const ast.Node) bool {
    if (fb.data != .block or fb.data.block.stmts.len != 1) return false;
    const s = fb.data.block.stmts[0];
    const v = (if (s.data is .return_expr r) r else null) ?? return false;
    return switch (v.data) {
        .comptime_expr => true,
        .catch_expr => |c| c.lhs.data == .comptime_expr,
        .binary => |x| x.op == .question2 and x.lhs.data == .comptime_expr,
        else => false,
    };
}

// 没有运行时实参的 fn 实例、体走下去就是 return 一个常量（simd.has("sse2") 在 --cpu 的档里）：调用处直接是这个常量，
// #is_constant、编译期就知道条件的 if / switch（包括提前 return 的写法）都认（不然要等 LLVM 内联完才折掉）。
// 实例的体这时查（只查这种小的：几句以内）
fn constant_inline(b: *Body, inst: *hir.Function) ?*hir.Expr {
    if (inst.decl.body == null) return null;
    const fb = inst.decl.body;
    if (!inst.inline_always and !gives_comptime(fb)) return null;
    b.x.c.w.borrow(inst.decl);
    if (fb.data != .block or fb.data.block.stmts.len > 4) return null;
    if (!ensure_body(b.x.c.w, inst)) return null;
    const body = inst.body ?? return null;
    const v = sole_return(body.stmts.items) ?? return null;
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

// 记下 lambda 的参数是什么类型（编译器造的、查询里分组聚合的 lambda）
pub fn know_lambda(b: *Body, n: *ast.Node, params: []const *Type) void {
    top_body(b).lambda_params.put(b.al(), n, params);
}

fn top_body(b: *Body) *Body {
    var top = b;
    while (top.parent) |p| top = p;
    return top;
}

// lambda 自己带着的参数类型：都写了（|x: i32, y: i32|）或者编译器知道；有一个没有就是 null
fn lambda_types(b: *Body, n: *ast.Node) ?[]const *Type {
    if (top_body(b).lambda_params.get(n)) |ts| return ts;
    const params = n.data.lambda.params;
    for p in params { if (p.ty == null) return null; }
    const out = mem.alloc(b.al(), *Type, params.len);
    for p, i in params, [0..) { out[i] = resolve_type(b.ctx(), p.ty); }
    return out;
}

// 外面没给函数类型、参数的类型都知道的 lambda：结果类型从体来（同 Fn(T) $R）
fn own_lambda_type(b: *Body, n: *ast.Node, lam: ast.Lambda) ?*Type {
    if (lam.body == null) return null;
    const ps = lambda_types(b, n) ?? return null;
    var never = false;
    var ret = lambda_body_type(b, n, ps, &never) ?? return null;
    if (is_err(ret)) return ret;
    // const fail = |what| => { …; return error.x; }：调了就回不来，x ?? try fail("…") 才接得上
    if (never) ret = b.tt().error_union(b.tt().noreturn_t);
    return b.tt().closure(b.tt().function(ps, ret));
}

// 参数写着 Fn(T) $R（*fn (T) $R），实参是 lambda：T 都知道了就照它试查体，把 $R 推进 env；还不知道、没有要推的就不动。
// 体里有错（报过了）给 false
fn infer_result(
    b: *Body, tpl: Ctx, param: ?*ast.Node, lam: *ast.Node, env: *Env, vars: []const []const u8
) bool {
    const pt = param ?? return true;
    const fp = if (pt.data is .ptr_type x) x.elem else pt; // f: *fn (S) $R 同 Fn(S) $R
    if (fp.data != .fn_type or fp.data.fn_type.ret == null) return true;
    const ft = fp.data.fn_type;
    const a = b.al();
    const m = tpl.c;
    var wanted: RawList([]const u8) = .{};
    defer wanted.deinit(a);
    infer_vars(ft.ret, &wanted, a);
    var known = true;
    for v in wanted.items { known = known and env.contains(v); }
    if (known) return true;
    const mark = m.w.mark();
    var ps = List(*Type).init(a);
    defer ps.deinit();
    var ok = true;
    for q in ft.params {
        const t = resolve_type(tpl, q);
        ok = ok and !is_err(t);
        ps.push(t);
    }
    ok = ok and m.w.errors == mark.errors;
    m.w.rewind(mark);
    if (!ok) return true;
    const rt = lambda_body_type(b, lam, ps.items) ?? return true;
    if (is_err(rt)) return false;
    infer(b, ft.ret, rt, env, vars);
    return true;
}

// lambda 实参的体按参数的类型试查一遍，拿它的类型（推 Fn(T) $R 的 $R）：顺带造的 lambda 不留（造出来的泛型实例留着：实例的缓存记着它）。
// 查得出类型的、语句块的，报的错不留（后面照真的函数类型再查，会再报）；表达式查不出类型是因为体里有错的：错留着，给错误类型——
// 不然只剩一句“推不出类型”，真正的错看不见
fn lambda_body_type(b: *Body, n: *ast.Node, ps: []const *Type, never: ?*bool = null) ?*Type {
    const lam = n.data.lambda;
    const body = lam.body ?? return null;
    if (lam.params.len != ps.len) return null;
    const w = b.x.c.w;
    if (body.data == .assign) return b.tt().void_t; // |x| => a.n = x：没有结果
    const mark = w.mark();
    const fns = w.functions.items.len;
    if (body.data == .block) { // 语句块：照返回 void 的查一遍，碰到的 return 记下类型；没有带值的 return 就是 void
        const count = b.x.c.lambda_count;
        var got = Returns{};
        b.trial = &got;
        _ = lambda_with(b, n, lam, b.tt().closure(b.tt().function(ps, b.tt().void_t)), null, null);
        b.trial = null;
        b.x.c.lambda_count = count;
        if (got.first == null and got.null_ and w.errors != mark.errors) { // return null 和一个有错的 return：说那个错
            drop_functions(b, fns);
            return b.tt().error_t;
        }
        drop_trial(b, mark, fns);
        if (never) |p| p.* = got.first == null and got.fails and got.ends;
        var t = got.first ?? if (got.null_) return null else b.tt().void_t;
        if (got.null_ and t.data != .optional and t.data != .void_) t = b.tt().optional(t);
        return if (got.fails and t.data != .error_union) b.tt().error_union(t) else t;
    }
    b.push_scope();
    for lp, i in lam.params, [0..) {
        const cap = lp.pattern;
        if (cap.destructure or cap.name == "_") continue;
        b.names.push(b.al(), .{ .name = cap.name, .local = hidden_local(b, cap.name, ps[i], cap.span) });
    }
    const v = check(b, body, null);
    b.pop_scope();
    if (is_err(v.ty) and w.errors != mark.errors) {
        drop_functions(b, fns);
        return v.ty;
    }
    drop_trial(b, mark, fns);
    if (is_err(v.ty) or v.ty.is_untyped()) return null;
    return v.ty;
}

// 试查时报的错、造的 lambda 都不要
fn drop_trial(b: *Body, mark: World.Mark, fns: usize) void {
    b.x.c.w.rewind(mark);
    drop_functions(b, fns);
}

fn drop_functions(b: *Body, fns: usize) void {
    const w = b.x.c.w;
    if (b.func) |of| {
        const pre = fmt.alloc_print(b.al(), $"{of.symbol}.");
        var k = fns;
        for x in w.functions.items[fns..] {
            if (x.symbol.starts_with(pre)) continue;
            w.functions.items[k] = x;
            k += 1;
        }
        w.functions.items = w.functions.items[0..k];
    }
}

// 类型函数的实例在检查时跑一遍（eval.bsl），得到类型；同一个实例只跑一次，各处拿到同一个类型；类型函数自己不生成
fn type_fn_result(b: *Body, inst: *hir.Function, at: ast.Span) *hir.Expr {
    if (inst.type_result) |t| return type_value(b, t, at);
    if (inst.ty.!.data.function.params.len != 0) {
        rep(
            b, "S005", at,
            $"a type function runs at compile time, so its parameters must be too: write 'T: type' or 'comptime n: usize' ('{inst.display}')"
        );
        return error_expr(b, at);
    }
    if (inst.making) {
        if (inst.type_made) |t| { inst.self_used = true; return type_value(b, t, at); } // struct { next: ?*Node(T) }、方法和运算符的签名里的自己
        rep(b, "S028", at, $"'{inst.display}' needs its own result while making it (a type function can't use itself)");
        return error_expr(b, at);
    }
    const w = b.x.c.w; // fn F(T: type) type { return struct { x: F(F(T)) }; }：同 type_instance，套得太深就停
    const deep = #max(if (inst.env) |env| env_depth(env) else 1, w.instancing + 1);
    if (keeps_growing(b.x.c, inst.decl.name, deep, 0, b.at(at), max_made_depth)) return error_expr(b, at);
    w.instancing += 1;
    defer w.instancing -= 1;
    inst.making = true;
    inst.comptime_only = true;
    const tt = b.tt();
    const run = mk(b, tt.meta_t, at, .{ .call = .{ .callee = inst, .args = &.{} } });
    const first = b.x.c.w.diags.items.len;
    const r = ct_eval(b, run, b.at(at), false);
    inst.making = false;
    const t = if (r != null and r.data == .type_value) r.data.type_value else tt.error_t;
    if (!is_err(t)) guesses.keep_made(b.x.c.w, first);
    // 返回的就是它体里写的那个 struct { … }：是这个函数的一个实例，推断时按参数对（fn f(x: Tabs($T))）；返回别处的类型的不算
    if (inst.type_made != null and inst.type_made == t) { if (t.named()) |nd| nd.maker = inst.decl; }
    if (inst.type_made != null and inst.type_made != t and !is_err(t)) { // 里面当成自己用了，返回的却是另一个
        if (inst.self_used)
            rep(
                b, "S028", at,
                $"'{inst.display}' uses its own result inside a 'struct {{ … }}' that isn't what it returns in the end"
            );
    }
    inst.type_result = t;
    // 没造成类型：报的错可能正在被退回去（推断泛型参数的类型时试着解析），实例留着的话之后都悄悄拿到出错的类型、错没了；
    // 拿掉它，下次用到时重造、体重查、错照报
    if (is_err(t) and inst.inst_key.len != 0) _ = b.x.c.w.mods[inst.inst_mod].fn_instances.remove(inst.inst_key);
    return type_value(b, t, at);
}

// Fn 的函数真正的签名：前面多一个上下文（不透明的指针）
pub fn with_ctx(b: *Body, sig: *Type) *Type {
    const tt = b.tt();
    const f = sig.data.function;
    var ps = List(*Type).init(b.al());
    defer ps.deinit();
    ps.push(tt.pointer(tt.u8_t(), true, false, false));
    ps.append_slice(f.params);
    return tt.function(ps.items, f.ret);
}

// Fn(T) $R：参数里的类型都推出来了，差的 v 只在结果里
fn only_result(pt: ?*ast.Node, v: []const u8, env: *const Env, a: mem.Allocator) bool {
    const t = pt ?? return false;
    const fp = if (t.data is .ptr_type x) x.elem else t;
    if (fp.data != .fn_type) return false;
    var mine: RawList([]const u8) = .{};
    defer mine.deinit(a);
    for q in fp.data.fn_type.params { infer_vars(q, &mine, a); }
    for x in mine.items { if (x == v or !env.contains(x)) return false; }
    return true;
}

// 参数的类型写着是函数时，它收几个
fn wanted_params(pt: ?*ast.Node) ?usize {
    const t = pt ?? return null;
    const fp = if (t.data is .ptr_type x) x.elem else t;
    return if (fp.data is .fn_type f) f.params.len else null;
}

// 按绑定造（或者找到已经造过的）泛型函数的实例；在模板所在的模块 m 里
fn untyped_param(l: ast.Lambda) ?*const ast.LambdaParam {
    for *p in l.params { if (p.ty == null) return p; }
    return null;
}

pub fn fn_instance(
    b: *Body, m: *Checker, f: *ast.FnDecl, owner: ?*Type, fixed: []?hir.Value, checked: []?*hir.Expr,
    lams: []?*ast.Node, at: ast.Span
) ?*hir.Function {
    const a = b.al();
    const env = mem.create(a, hir.Env);
    env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            env.add(a, te);
        }
    }
    const scratch = mem.c_allocator(); // 用完就放：放在区里的话，分析完才还
    var vars: RawList([]const u8) = .{};
    defer vars.deinit(scratch);
    for p in f.params { infer_vars(p.ty, &vars, scratch); }
    const tpl = Ctx{ .c = m, .owner, .env };
    for p, i in f.params, [0..) { // 按位置推；第一个实参推不出时后面写 T 的实参也能推
        if (checked[i]) |c| {
            infer(b, p.ty, c.ty, env, vars.items);
        } else if (fixed[i]) |v| {
            if (v == .expr) infer(b, p.ty, v.expr.ty, env, vars.items); // comptime s: $S：按常量的类型推
        }
    }
    for p, i in f.params, [0..) {
        const v = fixed[i] ?? continue;
        var x = v;
        // 落到参数的类型上；类型里可以有推断变量（parents: []const $P, comptime key: Field(P)），所以在推完以后
        if (x == .int) x = .{ .int = .{ .v = x.int.v, .ty = resolve_type(tpl, p.ty) } };
        env.put(a, p.name, x);
    }
    // Fn(T) $R 的 $R：别的推出来以后，lambda 实参的体在调用处试着查一遍得到它的类型
    for p, i in f.params, [0..) {
        const ln = lams[i] ?? continue;
        if (!infer_result(b, tpl, p.ty, ln, env, vars.items)) return null;
    }
    // where T: Shape：在调用处查满足没有；记在实例上（T 没有的方法用接口的默认实现）
    var unbound = false;
    for v in vars.items { unbound = unbound or !env.contains(v); }
    var bounds = List(hir.Bound).init(a);
    for wi in f.where {
        if (unbound) break;
        const st = resolve_type(tpl, wi.subject);
        const it_t = resolve_type(tpl, wi.iface);
        if (it_t.data != .interface_) {
            if (!is_err(it_t))
                m.err(
                    "S027", m.at(wi.iface.!.span),
                    fmt.alloc_print(a, $"'where' needs an interface, found {tname(b, it_t)}")
                );
            continue;
        }
        if (!is_err(st)) {
            if (satisfies(b, st, it_t.data.interface_)) |why| {
                rep(b, "S027", at, $"{why}");
                receiver_fix(b, st, it_t.data.interface_);
                return null;
            }
        }
        // where T: A + B：拼起来的接口里同名的方法用哪个的默认实现看不出来，报错
        for prev in bounds.items {
            if (prev.ty != st or prev.iface == it_t.data.interface_) continue;
            for mm in it_t.data.interface_.methods.items {
                if (prev.iface.method_index(mm.name) != null) {
                    m.err(
                        "S027", m.at(wi.iface.!.span),
                        fmt.alloc_print(
                            a,
                            $"'{tname(b, st)}' is constrained by two interfaces that both have a method '{mm.name}': which default to use is unclear; drop one, or put the method in one interface that uses the other"
                        )
                    );
                }
            }
        }
        bounds.push(.{ .ty = st, .iface = it_t.data.interface_ });
    }
    // 只在回调参数中出现的类型，按回调每次调用的实参推断（如 SIMD 尾部的宽度）。
    if (vars.items.len != 0) {
        var in_blocks: RawList([]const u8) = .{};
        var elsewhere: RawList([]const u8) = .{};
        for p in f.params {
            if (p.ty != null and p.ty.data == .fn_type and p.ty.data.fn_type.closure) {
                for q in p.ty.data.fn_type.params { infer_vars(q, &in_blocks, a); }
                infer_vars(p.ty.data.fn_type.ret, &elsewhere, a);
            } else {
                infer_vars(p.ty, &elsewhere, a);
            }
        }
        infer_vars(f.ret, &elsewhere, a);
        for v in in_blocks.items {
            if (!env.contains(v) and !elsewhere.items.contains(v)) env.put(a, v, .{ .ty = b.tt().per_paste() });
        }
        elsewhere.deinit(a);
        in_blocks.deinit(a);
    }
    var key_args = List(hir.Value).init(a);
    defer key_args.deinit();
    for v in vars.items {
        const bound_v = env.get(v);
        if (bound_v == null) {
            for c0 in checked { // 推不出来是因为实参本身报过错（比如翻不成 SQL 的查询）：不再跟一个 S026
                const c = c0 ?? continue;
                if (types.has_error(c.ty)) return null;
            }
            var who: []const u8 = v;
            var literal: ?*hir.Expr = null;
            var odd: ?*hir.Expr = null; // 有类型、但和参数的样子对不上的那个实参
            var wanted: []const u8 = "";
            for p, i in f.params, [0..) {
                var mine: RawList([]const u8) = .{};
                defer mine.deinit(a);
                infer_vars(p.ty, &mine, a);
                if (!mine.items.contains(v)) continue;
                who = p.name;
                if (lams[i]) |l|
                    if (l.data == .lambda) if (wanted_params(p.ty)) |n| if (n != l.data.lambda.params.len) {
                        const got = l.data.lambda.params.len;
                        rep(
                            b, "S010", l.span,
                            $"this lambda takes {got} parameter{if (got == 1) "" else "s"}, but '{f.name}' calls it with {n}: '{m.span_text(m.at(p.ty.!.span))}'"
                        );
                        return null;
                    };
                if (lams[i]) |l| { // co.generator(u32, .{}, |y, n: u32| => …)：y 的类型没处来
                    if (l.data == .lambda and only_result(p.ty, v, env, a)) { // 参数的类型都知道了：看不出的是它给什么
                        rep(
                            b, "S026", l.span,
                            $"nothing says what this lambda gives '{f.name}': all it gives is null (or errors), so write the type on one of them, 'null as ?T' (an error handed on as a value: 'e as ?anyerror')"
                        );
                        return null;
                    }
                    if (l.data == .lambda) if (untyped_param(l.data.lambda)) |x| {
                        rep(
                            b, "S026", x.pattern.span,
                            $"nothing says what type '{x.pattern.name}' has: '{f.name}' takes any function here, so its parameters are written with their types, '|{x.pattern.name}: T| => …'"
                        );
                        doc_note(b, f, m.unit); // 它的说明里常写着这时该怎么写
                        return null;
                    };
                }
                if (checked[i]) |c1| {
                    if (c1.ty.is_untyped()) {
                        literal = c1;
                    } else if (odd == null) {
                        odd = c1;
                        if (p.ty) |pt| wanted = m.span_text(m.at(pt.span));
                    }
                }
                // Box($T) 对上的不是 Box 的实例：别的类型，或者 Box 是类型函数、返回的是别处声明的类型
                const callee = constructor_name(p.ty.!) ?? break;
                var got = if (checked[i]) |c0| c0.ty else break;
                if (got.data == .pointer) got = got.data.pointer.elem;
                const nd = got.named() ?? break;
                if (nd.ctor != null or nd.maker != null) break;
                rep(
                    b, "S026", at,
                    $"can't infer '{v}': {tname(b, got)} isn't an instance of '{callee}' (a type function's result keeps its arguments only when it returns its own 'struct {{ … }}')"
                );
                return null;
            }
            if (odd) |x| {
                if (literal == null and wanted.len != 0) { // destroy(a, x.*)：要 *$T，给的是 Clip
                    const one = f.name == "free" and x.ty.data == .pointer and !x.ty.data.pointer.many;
                    // free(a, xs)，xs 是列表：它占的多半比 .items 长，照 .items 放大小就不对——自己放
                    const drop = if (f.name == "free") method_of(b.x.c.w, x.ty, "deinit") else null;
                    const wrote: Fn(*const hir.Expr) []const u8 = |e| => n_text(b, .{
                        .begin = e.span.begin,
                        .end = e.span.end
                    });
                    const with = if (drop) |d| (if (d.decl.params.len > 1) (if (checked[0]) |c| wrote(c) else "a")
                        else "")
                        else "";
                    const gives_back = if (drop == null) "" else fmt.alloc_print(a, $"{wrote(x)}.deinit({with})");
                    const hint = if (wanted.starts_with("*") and x.ty.data != .pointer) "; pass its address, with '&'"
                        else if (one) ": one object made by 'mem.new' or 'mem.create' goes back with 'mem.destroy(a, p)'"
                        else if (gives_back.len != 0) fmt.alloc_print(
                            a, $": it gives its memory back itself, '{gives_back}'"
                        )
                        else if (wanted.starts_with("[]") and elements_field(x.ty) != null)
                        fmt.alloc_print(a, $"; pass its '.{elements_field(x.ty).!}'")
                        else "";
                    rep(
                        b, "S002", .{ .begin = x.span.begin, .end = x.span.end },
                        $"'{f.name}' takes {wanted} for '{who}', found {tname(b, x.ty)}{hint}"
                    );
                    if (hint.starts_with("; pass its '.")) {
                        const end = b.at(.{ .begin = x.span.end, .end = x.span.end });
                        const more = fmt.alloc_print(a, $".{elements_field(x.ty).!}");
                        b.x.c.fix(fmt.alloc_print(a, $"pass its '{more}'"), end, more);
                    }
                    if (gives_back.len != 0 and n_text(b, at).starts_with("mem.free(")) b.x.c.fix(
                        fmt.alloc_print(a, $"write '{gives_back}'"), b.at(at), gives_back
                    );
                    if (one) if (n_text(b, at).index_of("free")) |k| {
                        const from = at.begin + k as u32;
                        b.x.c.fix(
                            "give one object back with 'destroy'", b.at(.{ .begin = from, .end = from + 4 }), "destroy"
                        );
                    };
                    return null;
                }
            }
            // 照写的那个字面量举例：half(3.0) → 3.0 as f64
            const text = if (literal) |x| n_text(b, .{ .begin = x.span.begin, .end = x.span.end }) else "";
            const ty: []const u8 = if (literal != null and literal.ty.data == .untyped_float) "f64" else "i32";
            const shown = if (text.len == 0 or text.len > 24) "3" else text;
            rep(b, "S026", at, $"can't infer the type of '{who}': give the literal a type, e.g. '{shown} as {ty}'");
            if (literal != null and text.len != 0) {
                const end = Span{ .unit = b.at(at).unit, .begin = literal.span.end, .end = literal.span.end };
                const new = fmt.alloc_print(b.al(), $" as {ty}");
                b.x.c.guess(fmt.alloc_print(b.al(), $"write '{text}{new}'"), end, new);
            }
            return null;
        }
        key_args.push(bound_v);
    }
    for p in f.params {
        if (p.is_comptime or is_type_kw(p.ty)) key_args.push(env.get(p.name) ?? return null);
    }
    for k in key_args.items {
        if (k == .ty and types.has_error(k.ty)) return null; // 实参里带着报过错的类型：不造实例（错报过了）
    }
    // 键在临时的地方拼：多半查得到，查到就不要了（实参里有查询的整棵树时一个键几十 KB；a 活到整份分析结束）
    var tmp = mem.Arena.init(mem.c_allocator());
    defer tmp.deinit();
    const ta = tmp.allocator();
    const key_text = types.bounded(ta, args_text(ta, key_args.items, true));
    const fp: u64 = #int_from_ptr(f);
    const op: u64 = if (owner != null) #int_from_ptr(owner) else 0;
    const looked = fmt.alloc_print(ta, $"{fp}/{op}{key_text}");
    if (m.fn_instances.get(looked)) |fn_| return fn_;
    const key = mem.dupe(a, u8, looked);
    const func = new_function(Ctx{ .c = m, .owner, .env }, f, owner, true);
    if (key_args.items.len != 0) {
        func.symbol = fmt.alloc_print(a, $"{func.symbol}{key_text}");
        func.display = fmt.alloc_print(a, $"{func.display}{args_text(ta, key_args.items, false)}");
    }
    func.site = b.used_at(at);
    func.made_in = b.func;
    func.bounds = bounds.to_owned_slice();
    m.fn_instances.put(a, key, func);
    func.inst_key = key;
    func.inst_mod = m.unit;
    const first_diag = m.w.diags.items.len;
    // 编译期参数不在签名里（comptime key: Field(T)）：类型在这里算一遍，写错了要报——查实参时是试着算的，报的错退掉了
    for p in f.params { if (p.is_comptime and !has_infer(p.ty)) _ = resolve_type(tpl, p.ty); }
    resolve_signature(m.w, func);
    if (m.w.diags.items.len > first_diag) { // 签名里的错也指到调用处
        m.w.note_since(first_diag, func.site, fmt.alloc_print(a, $"in the instance '{func.display}' made here"));
        note_made_chain(m.w, first_diag, func);
    }
    return func;
}

// ---------------------------------------------------------------- lambda、函数当值、调一个值（syntax.md 第 13 节）

// lambda 的体是单独的一段（单独的 Body），外层的局部变量经上下文拿：上下文的第 j 个字段是 captured[j] 的地址
pub const Frame = struct {
    ctx: ?*hir.Local, // 没有的是交给 *fn 的（C 的函数指针，不能捕获）
    ctx_type: ?*Type, // 上下文的结构体
    captured: RawList(*hir.Local) = .{},
    by_value: bool = false, // 查询当值的生成器：用到什么拷什么（上下文是按值传的结构体参数，字段就是值）
    boxed: bool = false, // #fn_box：只能用列出来的（一开始就在 captured 里，字段是拷来的值，改不了）
};

// 这个 lambda（或者包着它的）正是 const name = |…| => … 的初值，没写类型
fn names_itself(b: *const Body, name: []const u8) bool {
    var p: ?*const Body = b; // 推结果类型时体就在写它的那一段里试查（own_lambda_type）
    while (p) |o| {
        if (o.naming == name) return true;
        p = o.parent;
    }
    return false;
}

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
    code_index.index_captured(b, span, l); // 经上下文拿的：结果不是 .local，登记时认不出，这里按原来的变量登记
    if (is_err(l.ty)) { // 声明它的那句已经报过错：没有类型，抓不了
        l.used = true;
        return error_expr(b, span);
    }
    const fr = b.frame;
    const ctx = fr.ctx;
    if (ctx == null) {
        rep(
            b, "S002", span,
            $"this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '{l.name}'"
        );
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
        fr.captured.push(b.al(), l);
        const ft = if (fr.by_value) l.ty else b.tt().pointer(l.ty, !l.is_mut, false, false);
        st_info.fields.push(b.al(), .{ .name = l.name, .ty = ft, .span = .{} });
    }
    const pt = st_info.fields.items[j].ty;
    if (fr.by_value) return mk(b, pt, span, .{ .field = .{ .base = local_ref(b, ctx, span), .index = j as u32 } }); // 字段就是值
    const c = mk(b, fr.ctx_type.!, span, .{ .deref = local_ref(b, ctx, span) });
    const f = mk(b, pt, span, .{ .field = .{ .base = c, .index = j as u32 } });
    return mk(b, l.ty, span, .{ .deref = f });
}

// lambda 里要拆的参数（|.{ .x, .y }|）：参数是一个隐藏的局部变量，体的开头拆
const ParamPattern = struct { cap: *ast.Capture, local: *hir.Local };

// 不知道函数类型的 lambda（调用出错了、占位实例里猜的类型参数）：LSP 时照样试查体——参数当捕获声明（写了类型的按写的），
// 体里用到的外层局部变量、字段、函数照常登记；不开索引时什么都不做
fn lambda_untyped(b: *Body, n: *ast.Node, lam: ast.Lambda) *hir.Expr {
    const body = lam.body ?? return error_expr(b, n.span);
    if (b.x.c.w.opts.index == null or b.func == null) return error_expr(b, n.span);
    const caps = mem.alloc(b.al(), ast.Capture, lam.params.len);
    const cap_types = mem.alloc(b.al(), ?*Type, lam.params.len);
    for p, i in lam.params, [0..) {
        caps[i] = p.pattern.*;
        cap_types[i] = if (p.ty) |t| resolve_type(b.ctx(), t) else null;
    }
    shadow_loop_typed(b, body, caps, cap_types);
    return error_expr(b, n.span);
}

// |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获
pub fn lambda(b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type) *hir.Expr {
    return lambda_with(b, n, lam, expected0, null, null);
}

// xs.sort_by(|t| => t.priority)：别的语言里给一个键，这里要的是“前一个排不排在后一个前面”。给出照键比的写法；不是这种情形是 null
fn before_lambda(b: *Body, lam: ast.Lambda, params: []const *Type, ret: *Type) ?[]const u8 {
    if (lam.params.len != 1 or params.len != 2 or params[0] != params[1] or ret.data != .bool_) return null;
    const body = lam.body ?? return null;
    if (body.data is .block) return null;
    const it = lam.params[0].pattern.name;
    if (it.len == 0) return null;
    const key = b.x.c.span_text(b.at(body.span));
    const names: [2][]const u8 = if (b.find_local("a") == null and b.find_local("b") == null) .{ "a", "b" }
        else .{ "x", "y" };
    var out: [2][]const u8 = undefined;
    for *to, name in &out, names {
        var text = List(u8).init(b.al());
        var from: usize = 0;
        while (find_word(key, it, from)) |i| {
            text.append_slice(key[from..i]);
            text.append_slice(name);
            from = i + it.len;
        }
        text.append_slice(key[from..]);
        to.* = text.to_owned_slice();
    }
    const of = field_type(params[0], body, it);
    return if (of != null and types.is_string(of)) fmt.alloc_print(
        b.al(), $"|{names[0]}, {names[1]}| => {out[0]}.compare({out[1]}) < 0"
    )
        else fmt.alloc_print(b.al(), $"|{names[0]}, {names[1]}| => {out[0]} < {out[1]}");
}

// it、it.name、it.user.name 是什么类型（it 的类型是 t）；别的写法看不出来，是 null
fn field_type(t: *Type, n: *const ast.Node, it: []const u8) ?*Type {
    switch (n.data) {
        .ident => |name| return if (name == it) t else null,
        .field => |f| {
            const base = field_type(t, f.base, it) ?? return null;
            const own = if (base.data == .pointer and !base.data.pointer.many) base.data.pointer.elem else base;
            if (own.data != .struct_) return null;
            return own.data.struct_.fields.items[own.data.struct_.field_index(f.name) ?? return null].ty;
        },
        else => return null,
    }
}

// boxed：#fn_box 列出来的局部变量——上下文按值放它们（类型交给 box_ctx），结果的 make_closure 不带上下文，由 #fn_box 接上
fn lambda_with(
    b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type, boxed: ?[]const *hir.Local, box_ctx: ?**Type
) *hir.Expr {
    const found_expected = expected0 ?? own_lambda_type(b, n, lam);
    if (found_expected == null) {
        rep(
            b, "S006", n.span,
            $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R'), or give every parameter one ('|x: i32| => x + 1')"
        );
        return lambda_untyped(b, n, lam);
    }
    var expected = found_expected;
    if (is_err(expected)) return lambda_untyped(b, n, lam);
    if (expected.data == .error_union) expected = expected.data.error_union.payload; // !Fn(…)、?Fn(…)、!?Fn(…)：按 Fn 查、调用方再包上
    if (expected.data == .optional) expected = expected.data.optional;
    const tt = b.tt();
    var sig: ?*Type = null;
    if (expected.data == .closure) sig = expected.data.closure;
    if (expected.data == .pointer and expected.data.pointer.elem.data == .function) sig = expected.data.pointer.elem;
    const outer_fn = b.func; // 没有的是写在函数外面的（全局的初值、字段的默认值）：没有东西可抓，是个普通的函数
    const s = sig;
    if (s == null) { // 要的不是函数（界面的处理函数要 c.on(…) 造的）
        rep(b, "S002", n.span, $"expected {tname(b, expected0 ?? expected)}, found a lambda");
        spelling.type_note(b, expected);
        return lambda_untyped(b, n, lam);
    }
    const want = s.data.function;
    const in_query = top_body(b).lambda_params.contains(n); // 查询里收全部范围变量的 lambda：没全用上不报
    if (lam.params.len != want.params.len) {
        const plural = if (lam.params.len == 1) "" else "s";
        const both = before_lambda(b, lam, want.params, want.ret);
        const more = if (both) |x| fmt.alloc_print(b.al(), $" (whether the first goes before the second): '{x}'")
            else "";
        rep(
            b, "S010", n.span,
            $"this lambda takes {lam.params.len} parameter{plural}, but here it must take {want.params.len}{more}"
        );
        if (both) |x| b.x.c.fix("compare the two", b.at(n.span), x);
        return error_expr(b, n.span);
    }
    const c_ptr = expected.data != .closure;
    const c = b.x.c;
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl);
    const outer = if (outer_fn) |f| f.display else c.src().prefix;
    const outer_symbol = if (outer_fn) |f| f.symbol else fmt.alloc_print(b.al(), $"{c.src().prefix}.$top");
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer}.l{id}"), .name_span = n.span, .body = lam.body };
    const func = mem.create(b.al(), hir.Function);
    func.* = .{
        .decl,
        .display = decl.name,
        .symbol = fmt.alloc_print(b.al(), $"{outer_symbol}.l{id}"),
        .unit = c.unit,
        .home = if (outer_fn) |f| f.home else null,
        .lambda_of = outer_fn
    }; // 跟着所在的函数生成
    var frame = Frame{ .ctx = null, .ctx_type = null };
    var params = List(*hir.Local).init(b.al());
    var ps = List(*Type).init(b.al());
    defer ps.deinit();
    if (!c_ptr) {
        const ctx_t = tt.new_struct();
        const nd = ctx_t.named().!;
        nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx");
        nd.display = fmt.alloc_print(b.al(), $"{func.display} context");
        nd.state = .resolved;
        nd.unit = c.unit;
        const ctx = hidden_local(b, "__ctx", tt.pointer(ctx_t, true, false, false), n.span);
        ctx.is_param = true;
        params.push(ctx);
        ps.push(ctx.ty);
        frame = .{ .ctx, .ctx_type = ctx_t, .boxed = boxed != null };
        if (boxed != null) {
            for l in boxed {
                frame.captured.push(b.al(), l);
                ctx_t.data.struct_.fields.push(b.al(), .{ .name = l.name, .ty = l.ty, .span = .{} });
            }
        }
    }
    const errors = c.w.errors;
    var inner = Body{ .x = b.x, .func, .parent = b, .frame = &frame, .returns = b.trial };
    b.trial = null;
    inner.push_scope();
    var patterns = List(ParamPattern).init(b.al());
    defer patterns.deinit();
    for lp, i in lam.params, [0..) {
        const t = want.params[i];
        if (lp.ty) |tn| {
            const w2 = resolve_type(b.ctx(), tn);
            if (w2 != t and !is_err(w2) and !is_err(t))
                rep(b, "S002", tn.span, $"this parameter is {tname(b, t)} here, not {tname(b, w2)}");
        }
        const cap = lp.pattern;
        if (cap.by_ref)
            rep(
                b, "S005", cap.span,
                $"a lambda parameter is a name or a pattern ('|*x|' is for captures of 'for', 'if' and 'switch')"
            );
        const l = mem.create(b.al(), hir.Local);
        const pname = if (cap.destructure) fmt.alloc_print(b.al(), $"__arg{i}") else cap.name;
        l.* = .{
            .name = pname,
            .ty = t,
            .span = b.at(cap.span),
            .is_param = true,
            .hidden = cap.destructure,
            .param_index = ps.items.len as u32,
            .used = cap.quiet or in_query
        };
        if (cap.destructure) {
            patterns.push(.{ .cap, .local = l }); // |.{ .x, .y }|：体的开头拆
        } else if (cap.name != "_") {
            inner.names.push(b.al(), .{ .name = cap.name, .local = l });
        }
        params.push(l);
        ps.push(t);
    }
    func.ty = tt.function(ps.items, want.ret);
    func.params = params.to_owned_slice();
    const body_node = lam.body ?? return error_expr(b, n.span);
    const blk = new_block(&inner, body_node.span);
    for pp in patterns.items { destructure(&inner, pp.cap, local_ref(&inner, pp.local, pp.cap.span), blk, false); }
    if (body_node.data == .block) {
        push_stmts(&inner, blk, body_node.data.block.stmts);
        if (inner.returns) |r| r.ends = terminates(st(b, n.span, .{ .block = blk }));
    } else if (want.ret.data == .void_) {
        if (stmt(&inner, body_node)) |x| blk.stmts.push(b.al(), x); // |x| io.print(…)、|x| => a.n = x：当语句
    } else if (body_node.data is .assign x) { // 要一个值、写了赋值：filter(|x| => x.id = 3) 想的是比较
        const equal = x.op == .eq and want.ret.data == .bool_;
        rep(
            &inner, "S002", body_node.span,
            $"this lambda is to give {tname(b, want.ret)}, and an assignment gives nothing{if (equal) ": to compare write '=='" else ""}"
        );
        if (equal) {
            const at = b.at(.{ .begin = x.lhs.span.end, .end = x.rhs.span.begin });
            b.x.c.fix("write '=='", at, " == ");
        }
        skip_expr(&inner, x.lhs);
        skip_expr(&inner, x.rhs);
        return error_expr(b, n.span);
    } else {
        blk.stmts.push(b.al(), make_return(&inner, body_node.span, expr(&inner, body_node, want.ret)));
    }
    func.body = blk;
    finish_body(&inner, func, n.span, errors);
    func.captured = mem.dupe(b.al(), *hir.Local, frame.captured.items); // 调试信息：抓到的变量按原名看（生成时 debug.captured_vars）
    func.captured_by_value = frame.boxed;
    func.nullable_context = !c_ptr and frame.captured.items.len == 0;
    func.has_errors = c.w.errors > errors;
    c.w.functions.push(c.w.a, func);
    if (c_ptr) return mk(b, expected, n.span, .{ .fn_ref = func });
    if (box_ctx != null) {
        box_ctx.* = frame.ctx_type.!;
        return mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
    }
    if (frame.captured.items.len == 0) return mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
    // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）
    const ctx_t = frame.ctx_type.!;
    var inits = List(*hir.Expr).init(b.al());
    for l, j in frame.captured.items, [0..) {
        const place = place_in(b, l, n.span);
        inits.push(coerce(b, addr_of(b, place, n.span), ctx_t.data.struct_.fields.items[j].ty));
    }
    const cl = hidden_local(b, "__ctx", ctx_t, n.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, n.span, cl, mk(b, ctx_t, n.span, .{ .struct_init = inits.to_owned_slice() })));
    const addr = mk(b, tt.pointer(ctx_t, true, false, false), n.span, .{ .addr_of = local_ref(b, cl, n.span) });
    return stmt_expr(b, expected, n.span, pre, mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = addr } }));
}

// ---------------------------------------------------------------- #fn_box / #fn_free（syntax.md 第 13.3 节）

// std.core.mem 的 Allocator（接口）；没 import 时是空的
pub fn mem_allocator(w: *World) ?*Type {
    const s = std_decl(w, "std.core.mem", "Allocator") ?? return null;
    const t = s.ty ?? return null;
    return if (s.kind == .type and t.data == .interface_) t else null;
}

// 外层（自己和写这一段的那些段）叫 name 的局部变量
pub fn any_local(b: *Body, name: []const u8) ?*hir.Local {
    var p: ?*Body = b;
    while (p) |o| {
        if (o.find_local(name)) |l| return l;
        p = o.parent;
    }
    return null;
}

// #fn_box(a, [x, y] |e| => …)：要活得比这一帧长的 lambda。列出来的值按值拷进 a 分配的上下文，上下文前面 16 个字节的头
// 记大小和对齐（#fn_free 只拿到 Fn 也知道还多少）；lambda 里只能用列出来的外层变量；结果是 Fn(…)
// （要知道是哪种：变量的类型、参数），分配失败停下（同 mem.create）
pub fn fn_box(site: *const Site) *hir.Expr {
    const b = site.b;
    const bc = site.bc;
    const expected = site.expected;
    const s = site.n.span;
    const tt = b.tt();
    if (bc.args.len != 2 or bc.keep == null or bc.args[1].data != .lambda) {
        rep(
            b, "S010", s,
            $"#fn_box takes an allocator and a lambda with the values it keeps: '#fn_box(a, [x, y] |e| => …)'"
        );
        return error_expr(b, s);
    }
    var ct: ?*Type = null;
    if (expected != null) {
        var t = if (expected.data == .error_union) expected.data.error_union.payload else expected;
        if (t.data == .optional) t = t.data.optional; // 可空的回调字段：on_click: ?Fn(…)
        if (t.data == .closure) ct = t;
    } else {
        ct = own_lambda_type(b, bc.args[1], bc.args[1].data.lambda); // 参数的类型都写了
    }
    const w = b.x.c.w;
    const ai = mem_allocator(w);
    const a = check(b, bc.args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    if (ai == null or a.ty != ai) {
        const hint = if (ai != null) "" else " (import std.core.mem)";
        rep(b, "S002", bc.args[0].span, $"#fn_box needs a mem.Allocator first, found {tname(b, a.ty)}{hint}");
        return error_expr(b, s);
    }
    const fn_t = ct;
    if (fn_t == null) {
        rep(b, "S006", s, $"#fn_box needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, s);
    }
    var keep = List(*hir.Local).init(b.al());
    defer keep.deinit();
    // lambda 的帧拷了一份
    var vals = List(*hir.Expr).init(b.al());
    for k in bc.keep.names {
        const l = any_local(b, k.name);
        if (l == null) {
            rep(
                b, "S001", k.span,
                $"unknown local '{k.name}' in the list of #fn_box (it keeps values of local variables)"
            );
            return error_expr(b, s);
        }
        l.used = true;
        code_index.index_captured(b, k.span, l);
        keep.push(l);
        vals.push(place_in(b, l, k.span)); // 在这里算（lambda 里的 #fn_box 从外一层的上下文拿）
    }
    var ctx_t: *Type = tt.error_t;
    const made = lambda_with(b, bc.args[1], bc.args[1].data.lambda, fn_t, keep.items, &ctx_t);
    if (is_err(made.ty) or made.data != .make_closure) return error_expr(b, s);
    const it = ai.data.interface_;
    const alloc_slot = it.method_index("alloc") ?? return error_expr(b, s);
    const alloc_sig = iface_slot_sig(w, it, alloc_slot);
    const size = types.type_size(&tt.layout, ctx_t);
    const align = #max(types.type_align(&tt.layout, ctx_t), 16);
    const bytes = tt.pointer(tt.u8_t(), false, true, false);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const p = hidden_local(b, "__box", alloc_sig.data.function.ret, s);
    const ic = mem.create(b.al(), hir.IfaceCall);
    const alloc_args = [_]*hir.Expr{ num(b, s, 16 + size), num(b, s, align) };
    ic.* = .{
        .iface = av,
        .slot = alloc_slot as u32,
        .sig = alloc_sig,
        .args = mem.dupe(b.al(), *hir.Expr, &alloc_args)
    };
    pre.stmts.push(b.al(), var_stmt(b, s, p, mk(b, alloc_sig.data.function.ret, s, .{ .iface_call = ic })));
    // 要不到：停下（同 mem.out_of_memory）
    const why = mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = "out of memory" });
    const stop = st(b, s, .{ .expr = intrinsic(b, tt.noreturn_t, s, .panic, &.{why}) });
    const missing = mk(b, tt.bool_t, s, .{ .unary = .{
        .op = .not,
        .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, p, s) })
    } });
    pre.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = missing, .then = stop, .otherwise = null } }));
    // 头：大小、对齐；上下文在头后面，放拷的值
    const raw = mk(b, bytes, s, .{ .opt_value = .{ .opt = local_ref(b, p, s), .checked = false } });
    pre.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = word_at(b, s, raw), .rhs = num(b, s, size) } }));
    pre.stmts.push(
        b.al(),
        st(b, s, .{ .assign = .{ .lhs = word_at(b, s, byte_at(b, s, raw, 8)), .rhs = num(b, s, align) } })
    );
    const ctx_ptr = tt.pointer(ctx_t, false, false, false);
    const cl = hidden_local(b, "__ctx", ctx_ptr, s);
    pre.stmts.push(
        b.al(),
        var_stmt(b, s, cl, mk(b, ctx_ptr, s, .{ .cast = .{ .kind = .ptr_cast, .value = byte_at(b, s, raw, 16) } }))
    );
    const whole = mk(b, ctx_t, s, .{ .deref = local_ref(b, cl, s) });
    pre.stmts.push(
        b.al(),
        st(b, s, .{ .assign = .{ .lhs = whole, .rhs = mk(b, ctx_t, s, .{ .struct_init = vals.to_owned_slice() }) } })
    );
    const cc = mk(b, tt.pointer(ctx_t, true, false, false), s, .{ .cast = .{
        .kind = .slice_to_const,
        .value = local_ref(b, cl, s)
    } });
    const closure = mk(b, fn_t, s, .{ .make_closure = .{ .func = made.data.make_closure.func, .ctx = cc } });
    const res = stmt_expr(b, fn_t, s, pre, closure);
    return if (expected != null and expected != fn_t) coerce(b, res, expected) else res;
}

// #fn_free(a, f)：还回 #fn_box 分配的上下文（头里记着大小和对齐）
pub fn fn_free(site: *const Site) *hir.Expr {
    const b = site.b;
    const bc = site.bc;
    const s = site.n.span;
    const tt = b.tt();
    if (bc.args.len != 2) {
        rep(b, "S010", s, $"#fn_free takes the allocator and the Fn from #fn_box: '#fn_free(a, f)'");
        return error_expr(b, s);
    }
    const w = b.x.c.w;
    const ai = mem_allocator(w);
    const a = check(b, bc.args[0], null);
    const f = check(b, bc.args[1], null);
    if (is_err(a.ty) or is_err(f.ty)) return error_expr(b, s);
    if (ai == null or a.ty != ai) {
        rep(
            b, "S002", bc.args[0].span,
            $"#fn_free needs the mem.Allocator the Fn was boxed with, found {tname(b, a.ty)}"
        );
        return error_expr(b, s);
    }
    if (f.ty.data != .closure) {
        rep(b, "S002", bc.args[1].span, $"#fn_free takes an Fn from #fn_box, found {tname(b, f.ty)}");
        return error_expr(b, s);
    }
    const it = ai.data.interface_;
    const free_slot = it.method_index("free") ?? return error_expr(b, s);
    const free_sig = iface_slot_sig(w, it, free_slot);
    const bytes = tt.pointer(tt.u8_t(), false, true, false);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const raw = hidden_local(b, "__box", bytes, s);
    const ctx = mk(b, bytes, s, .{ .cast = .{ .kind = .closure_ctx, .value = f } });
    pre.stmts.push(
        b.al(),
        var_stmt(b, s, raw, mk(b, bytes, s, .{ .binary = .{ .op = .sub, .lhs = ctx, .rhs = num(b, s, 16) } }))
    );
    const size = word_at(b, s, local_ref(b, raw, s));
    const align = word_at(b, s, byte_at(b, s, local_ref(b, raw, s), 8));
    const total = mk(b, tt.usize_t(), s, .{ .binary = .{ .op = .add, .lhs = size, .rhs = num(b, s, 16) } });
    const ic = mem.create(b.al(), hir.IfaceCall);
    const free_args = [_]*hir.Expr{ local_ref(b, raw, s), total, align };
    ic.* = .{ .iface = av, .slot = free_slot as u32, .sig = free_sig, .args = mem.dupe(b.al(), *hir.Expr, &free_args) };
    pre.stmts.push(b.al(), st(b, s, .{ .expr = mk(b, free_sig.data.function.ret, s, .{ .iface_call = ic }) }));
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
    const sig = f.ty ?? return error_expr(b, span);
    var expected = expected0;
    if (expected != null and expected.data == .optional) expected = expected.data.optional;
    if (expected) |t| {
        if (is_err(t)) return error_expr(b, span);
        if (t.data == .closure) {
            if (t.data.closure != sig) {
                rep(
                    b, "S002", span,
                    $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}{by_pointer(b, sig, t) ?? ""}"
                );
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
        }
        if (t.data == .pointer and t.data.pointer.elem.data == .function) {
            if (t.data.pointer.elem != sig) {
                if (b.recast)
                    return mk(b, b.tt().pointer(sig, t.data.pointer.is_const, false, false), span, .{ .fn_ref = f });
                rep(
                    b, "S002", span,
                    $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}{by_pointer(b, sig, t) ?? ""}"
                );
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .fn_ref = f });
        }
        if (t.data != .anyval) {
            // 它返回的正是这里要的：多半是忘了调它（mem.c_allocator 当参数），不带参数的补一对括号。
            // 不是：多半是实参的次序、个数不对（thread.spawn(worker, .{}) 少了前面的分配器和选项），说这里要的是什么
            const returns = sig.data == .function and sig.data.function.ret == t;
            if (returns) {
                rep(
                    b, "S006", span,
                    $"'{name}' is a function: to use what it returns, call it ('{name}()'); as a value it needs a function type, 'Fn(…) R' or '*fn (…) R'"
                );
            } else {
                rep(
                    b, "S006", span,
                    $"expected {tname(b, t)}, found the function '{name}' (a function is a value only where a function type, 'Fn(…) R' or '*fn (…) R', is expected; to use what it returns, call it)"
                );
            }
            if (returns and sig.data.function.params.len == 0) {
                const at = b.at(span);
                b.x.c.fix("call it", .{ .unit = at.unit, .begin = at.end, .end = at.end }, "()");
            }
            return error_expr(b, span);
        }
    }
    return mk(b, b.tt().closure(sig), span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
}

// 具名函数交给 Fn：在用到的模块里生成 f.fn(ctx, …) { return f(…); }（每个模块一份）
fn thunk_for(b: *Body, f: *hir.Function) *hir.Function {
    const c = b.x.c;
    if (c.thunks.get(f)) |t| return t;
    const t = mem.create(b.al(), hir.Function);
    t.* = .{
        .decl = f.decl,
        .display = f.display,
        .symbol = fmt.alloc_print(b.al(), $"{f.symbol}.fn"),
        .unit = c.unit,
        .home = f.home,
        .udas = f.udas,
        .thunk_of = f
    }; // 属性跟着（#attr(f, T)）；跟着原函数生成
    const at = f.decl.name_span;
    forwards(b, t, f.ty.!, .{ .unit = f.unit, .begin = at.begin, .end = at.end }, |_, args| => .{
        .call = .{ .callee = f, .args }
    });
    c.thunks.put(b.al(), f, t);
    return t;
}

/// 函数指针（*fn (…) R 的变量）交给 Fn：上下文就是那个指针，生成的转接函数经它调（一种签名一份）。不分配、也不指着谁的栈
pub fn closure_of_pointer(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    if (e.data is .fn_ref f)
        return mk_at(b, to, e.span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
    const c = b.x.c;
    const sig = to.data.closure;
    const known = c.pointer_thunks.get(sig);
    const t = known ?? mem.create(b.al(), hir.Function);
    if (known == null) {
        const decl = mem.create(b.al(), ast.FnDecl);
        decl.* = .{ .name = "through_pointer", .name_span = .{ .begin = e.span.begin, .end = e.span.end } };
        t.* = .{
            .decl = decl,
            .display = "a function pointer",
            .symbol = fmt.alloc_print(b.al(), $"{c.src().prefix}.$pointer{c.pointer_thunks.len()}.fn"),
            .unit = c.unit
        };
        const lowered = sig;
        forwards(b, t, sig, e.span, |ctx, args| => {
            const cv = mem.create(b.al(), hir.CallValue);
            const callee = mk_at(b, e.ty, e.span, .{ .cast = .{ .kind = .ptr_cast, .value = ctx } });
            cv.* = .{ .callee, .lowered, .closure = false, .args };
            return .{ .call_value = cv };
        });
        c.pointer_thunks.put(b.al(), sig, t);
    }
    const ctx = mk_at(
        b, b.tt().pointer(b.tt().u8_t(), true, false, false), e.span, .{ .cast = .{ .kind = .ptr_cast, .value = e } }
    );
    return mk_at(b, to, e.span, .{ .make_closure = .{ .func = t, .ctx } });
}

// fn_ 的参数是 (ctx, sig 的那几个)，体只有一句：把 body 给的（收 ctx 和那几个参数）返回出去
fn forwards(
    b: *Body, fn_: *hir.Function, sig: *Type, at: Span, body: Fn(*hir.Expr, []*hir.Expr) hir.ExprData
) void {
    const tt = b.tt();
    const ret = sig.data.function.ret;
    var params = List(*hir.Local).init(b.al());
    var ps = List(*Type).init(b.al());
    defer ps.deinit();
    const ctx = mem.create(b.al(), hir.Local);
    ctx.* = .{
        .name = "__ctx",
        .ty = tt.pointer(tt.u8_t(), true, false, false),
        .span = at,
        .is_param = true,
        .hidden = true
    };
    params.push(ctx);
    ps.push(ctx.ty);
    var args = List(*hir.Expr).init(b.al());
    for pt, i in sig.data.function.params, [0..) {
        const l = mem.create(b.al(), hir.Local);
        l.* = .{
            .name = fmt.alloc_print(b.al(), $"a{i}"),
            .ty = pt,
            .span = at,
            .is_param = true,
            .hidden = true,
            .param_index = ps.items.len as u32
        };
        params.push(l);
        ps.push(pt);
        args.push(mk_at(b, pt, at, .{ .local = l }));
    }
    fn_.ty = tt.function(ps.items, ret);
    fn_.nullable_context = true;
    fn_.params = params.to_owned_slice();
    const call_e = mk_at(b, ret, at, body(mk_at(b, ctx.ty, at, .{ .local = ctx }), args.to_owned_slice()));
    const blk = mem.create(b.al(), hir.Block);
    blk.* = .{ .span = at };
    const s = mem.create(b.al(), hir.Stmt);
    s.* = .{
        .span = at,
        .data = if (ret.data == .void_) .{ .expr = call_e } else .{ .return_ = .{ .value = call_e } }
    };
    blk.stmts.push(b.al(), s);
    fn_.body = blk;
    b.x.c.w.functions.push(b.x.c.w.a, fn_);
}

// 调一个值：Fn（上下文排在实参前面）或者 *fn（C 的函数指针）
fn callable(t: *const Type) bool {
    return t.data == .closure or (t.data == .pointer and t.data.pointer.elem.data == .function);
}

fn call_value(b: *Body, n: *ast.Node, callee: *hir.Expr, args: []*ast.Node) *hir.Expr {
    if (is_err(callee.ty)) {
        for x in args { skip_expr(b, x); } // 实参里用到的变量照样算用过
        return error_expr(b, n.span);
    }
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
        const field = n.data == .call and n.data.call.callee.data == .field;
        if (field and args.len == 0) { // xs.count()：是字段，去掉括号就对
            const f = &n.data.call.callee.data.field;
            rep(
                b, "S011", n.data.call.callee.span,
                $"'{f.name}' is a field ({tname(b, callee.ty)}), not a method: read it without the '()'"
            );
            b.x.c.fix("drop the '()'", b.at(.{ .begin = f.name_span.end, .end = n.span.end }), "");
            return callee;
        }
        // req.stream(200, …)：stream 是字段，方法叫 respond_stream
        const near = if (field) method_around(b, &n.data.call.callee.data.field) else "";
        const more = if (near.len == 0) "" else fmt.alloc_print(b.al(), $"; the method is '{near}'");
        b.x.c.err(
            "S011", callee.span,
            fmt.alloc_print(b.al(), $"this is {tname(b, callee.ty)}, not a function, so it can't be called{more}")
        );
        if (near.len != 0)
            b.x.c.guess(
                fmt.alloc_print(b.al(), $"write '{near}'"), b.at(n.data.call.callee.data.field.name_span), near
            );
        return error_expr(b, n.span);
    }
    const want = s.data.function;
    if (args.len != want.params.len and !(want.variadic and args.len > want.params.len)) {
        const plural = if (want.params.len == 1) "" else "s";
        const more = if (want.variadic) " or more" else "";
        rep(
            b, "S010", n.span,
            $"this {tname(b, callee.ty)} takes {want.params.len}{more} argument{plural}, got {args.len}"
        );
        return error_expr(b, n.span);
    }
    var out = List(*hir.Expr).init(b.al());
    for a, i in args, [0..) {
        out.push(if (i >= want.params.len) c_vararg(b, a)
            else expr(b, a, if (want.params[i] == tt.per_paste()) null else want.params[i]));
    }
    const lowered = if (closure) with_ctx(b, s) else s;
    const cv = mem.create(b.al(), hir.CallValue);
    cv.* = .{ .callee, .lowered, .closure, .args = out.to_owned_slice() };
    return mk(b, want.ret, n.span, .{ .call_value = cv });
}

// 插值字符串和参数类型随调用点变化的泛型回调需要在调用处特化。
const PastedBody = struct { name: []const u8, node: *ast.Node, sig: *Type, used: bool = false }; // used：fn 的体里调到过它（展开过）

pub const Paste = struct {
    func: *hir.Function,
    caller: *Body, // 调用处（块回到这里查）
    bodies: RawList(PastedBody) = .{},
    interps: RawList(InterpArg) = .{}, // fmt.Interp 参数拿到的插值字符串
    result: ?*hir.Local = null, // 结果（void / noreturn 的没有）
    exit: *hir.While, // fn 的 return：写结果、跳出
};

pub fn find_pasted(pf: *Paste, name: []const u8) ?*PastedBody {
    for *pb in pf.bodies.items {
        if (pb.name == name) {
            pb.used = true;
            return pb;
        }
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
    for p in func.ty.data.function.params { if (is_interp(p) or generic_callback(b, p)) return true; }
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
// 正贴着的一层层里已经有它了（a 里调 a，或者 a 里调 c、c 里调 a）：给中间经过了谁（" (through 'c')"），没有是 null。
// 按类型、按编译期的数往下走的（每层是另一个实例）停得下来，只拦贴得太深的
fn never_ends(b: *const Body, func: *const hir.Function) ?[]const u8 {
    var deep: usize = 0;
    var last: ?*const hir.Function = null;
    var at = b.paste;
    while (at) |p| : (at = p.caller.paste) {
        if (p.func == func and !takes_comptime(func.decl) or deep > 64)
            return if (last) |x| fmt.alloc_print(b.x.al(), $" (through '{x.display}')") else "";
        if (last == null and p.func != func) last = p.func;
        deep += 1;
    }
    return null;
}

fn takes_comptime(f: *const ast.FnDecl) bool {
    for p in f.params { if (compile_time_param(p)) return true; }
    return false;
}

pub fn paste_call(
    b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call, pre: []const ?*hir.Expr
) *hir.Expr {
    const f = func.decl;
    b.x.c.w.borrow(f);
    index_callee(b, c, func); // 贴进来的没有调用的 HIR
    if (never_ends(b, func)) |through| {
        rep(
            b, "S019", n.span,
            $"it calls itself{through}, and what takes a fmt.Interp is written out where it's called, so that never ends: the part that repeats takes finished text, '[]const u8'"
        );
        return error_expr(b, n.span);
    }
    const sig = func.ty.!.data.function;
    const tt = b.tt();
    const self_n: usize = if (self_arg != null) 1 else 0;
    // 运行时的参数和它们的实参：编译期的参数也写在实参里（simd.each(8, xs, ys)），按位置对上、跳过它们；
    // self 的实参在 self_arg 中。
    var rparams = List(*ast.Param).init(b.al());
    defer rparams.deinit();
    var rargs = List(?*ast.Node).init(b.al());
    defer rargs.deinit();
    var rdecl = List(usize).init(b.al()); // 运行时参数在声明里是第几个（取默认值用）
    defer rdecl.deinit();
    for *p, k in f.params, [0..) {
        if (compile_time_param(p.*)) continue;
        rparams.push(p);
        rdecl.push(k);
        rargs.push(if (k < self_n) null else if (k - self_n < c.args.len) c.args[k - self_n] else null);
    }
    const total = self_n + c.args.len;
    var missing_ok = total <= f.params.len;
    for p in f.params[#min(total, f.params.len)..] { missing_ok = missing_ok and p.value != null; }
    if (!missing_ok) {
        if (format_call(b, n, func, c)) return error_expr(b, n.span);
        const empty = if (total == self_n and rparams.items.len == self_n + 1 and func.comptime_only)
            fmt.alloc_print(b.al(), $"; with nothing to say it's '{f.name}(\"\")'") else ""; // io.println()
        rep(
            b, "S010", n.span,
            $"'{types.brief(b.al(), func.display)}' takes {how_many(b, f.params, self_n)}, got {total - self_n}{param_names(b, func.decl.params, func.unit, self_n, c.args, n)}{empty}"
        );
        doc_note(b, func.decl, func.unit);
        if (empty.len != 0) fix(b, "print an empty line", .{ .begin = n.span.end - 1, .end = n.span.end - 1 }, "\"\"");
        memory_order_fix(b, n, func.decl.params[#min(self_n, func.decl.params.len)..], func.unit, c.args.len);
        _ = offer_lead(b, n, func, c.args, self_n);
        get_or(b, n, func, c.args, f.params.len - self_n);
        skip_args(b, c.args, if (sig.params.len == f.params.len) sig.params[self_n..] else &.{}); // 有编译期的参数时对不上位置
        return error_expr(b, n.span);
    }
    const errors_at_start = b.x.c.w.mark();
    const exit = new_while(b);
    exit.once = true;
    var pf = Paste{ .func, .caller = b, .exit };
    const blk = new_block(b, n.span);
    blk.inlined = func;
    blk.call_site = b.at(n.span);
    var binds = List(*hir.Local).init(b.al());
    defer binds.deinit();
    for pt, i in sig.params, [0..) {
        const arg = rargs.items[i];
        const p = rparams.items[i];
        if (is_interp(pt) and arg != null) { // fmt.Interp：插值字符串留着等 #write 展开（洞到时候回到这里查），别的要是一个字符串
            const a = arg;
            if (a.data == .istring) {
                pf.interps.push(b.al(), .{ .name = p.name, .parts = a.data.istring });
                continue;
            }
            if (a.data == .ident and b.paste != null) { // 外层 fn 的 Interp 原样转交下去：洞还在最初的调用处算
                if (find_interp(b.paste, a.data.ident)) |outer| {
                    pf.interps.push(b.al(), .{
                        .name = p.name,
                        .parts = outer.parts,
                        .value = outer.value,
                        .at = outer.at ?? b.paste.caller
                    });
                    continue;
                }
            }
            if (text_inside(a)) { // io.println(if (n == 1) $"{n} file" else "none")：走到哪支写哪支，当成只有一个洞的
                const one = mem.alloc(b.al(), ast.IStringPart, 1);
                one[0] = .{ .expr = a, .span = a.span };
                pf.interps.push(b.al(), .{ .name = p.name, .parts = one });
                continue;
            }
            var v = check(b, a, null);
            if (v.ty.data == .pointer and !v.ty.data.pointer.many and v.ty.data.pointer.elem.data == .array)
                v = coerce(b, v, tt.slice(v.ty.data.pointer.elem.data.array.elem, true)); // &buf
            if (is_err(v.ty)) return error_expr(b, n.span);
            if (is_interp(v.ty)) { // fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
                pf.interps.push(b.al(), .{ .name = p.name });
                continue;
            }
            if (!types.is_string(v.ty)) {
                // io.println(n)：数、bool、枚举放进 $"…" 就是文本，带改法
                const writes = v.ty.named() != null and method_of(b.x.c.w, v.ty, "format") != null; // 自己说得出怎么写成文字的
                const plain = v.ty.is_numeric() or v.ty.data == .bool_ or v.ty.data == .enum_ or writes;
                if (plain) {
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: put the value in one, '$\"{{…}}\"'"
                    );
                    const at = b.at(a.span);
                    b.x.c.w.fix("wrap it in $\"{…}\"", &.{
                        .{ .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, .text = "$\"{" },
                        .{ .span = .{ .unit = at.unit, .begin = at.end, .end = at.end }, .text = "}\"" }
                    });
                } else if (v.ty.data == .error_union and types.is_string(v.ty.data.error_union.payload)) { // io.println(json.pretty(…))
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: it may be an error, so put 'try' in front (hands the error on) or handle it with 'catch'"
                    );
                    const at = b.at(a.span);
                    const ret = if (b.func) |own| (if (own.ty) |x| x.data.function.ret else null) else null;
                    const put: Span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin };
                    if (ret != null and ret.data == .error_union) b.x.c.fix("write 'try' in front", put, "try ") // 错误有处可交
                    else b.x.c.guess("write 'try' in front", put, "try ");
                } else if (v.ty.data == .array and types.is_string(tt.slice(v.ty.data.array.elem, true))) { // [40]u8
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: as text it's a slice of it, '{n_text(b, a.span)}[0..]'"
                    );
                    fix(b, "write '[0..]'", .{ .begin = a.span.end, .end = a.span.end }, "[0..]");
                } else if (text_items(b, v.ty)) { // io.println(out)，out 是 List(u8)
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: its text is '{n_text(b, a.span)}.items'"
                    );
                    fix(b, "write '.items'", .{ .begin = a.span.end, .end = a.span.end }, ".items");
                } else if (!is_err(v.ty)) {
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: what is in it is shown with ':?', '$\"{{{n_text(b, a.span)}:?}}\"'"
                    );
                    const at = b.at(a.span);
                    b.x.c.guess("show what is in it", at, fmt.alloc_print(b.al(), $"$\"{{{n_text(b, a.span)}:?}}\""));
                }
                return error_expr(b, n.span);
            }
            pf.interps.push(b.al(), .{ .name = p.name, .value = coerce(b, v, tt.slice(tt.u8_t(), true)) });
            continue;
        }
        if (generic_callback(b, pt)) {
            if (arg == null or arg.data != .lambda) {
                rep(b, "S026", n.span, $"'{p.name}' needs a lambda whose parameter types can be inferred at each call");
                return error_expr(b, n.span);
            }
            pf.bodies.push(b.al(), .{ .name = p.name, .node = arg, .sig = pt.data.closure });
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
        const l = mem.create(b.al(), hir.Local);
        // 参数的声明属于被展开的函数。实参表达式 v 保留调用方自己的源码位置。
        l.* = .{ .name = p.name, .ty = v.ty, .span = b.x.c.at_unit(func.unit, p.span), .pasted_param = true };
        const binding = var_stmt(b, p.span, l, v);
        binding.span = l.span;
        blk.stmts.push(b.al(), binding);
        binds.push(l);
    }
    const ret = sig.ret;
    if (ret.data != .void_ and ret.data != .noreturn and !is_err(ret)) {
        const r = hidden_local(b, "__inline", ret, n.span);
        r.is_mut = true;
        pf.result = r;
        blk.stmts.push(b.al(), var_stmt(b, n.span, r, null));
    }
    // fn 的体：在它所在的模块里、带着它的绑定查；作用域只有参数，没有循环
    var ib = Body{
        .x = .{
            .c = &b.x.c.w.mods[func.unit],
            .owner = func.owner,
            .env = func.env,
            .self_t = func.self_t,
            .iface = func.iface,
            .bounds = func.bounds
        },
        .func = b.func,
        .paste = &pf
    };
    ib.push_scope();
    for l in binds.items { ib.names.push(b.al(), .{ .name = l.name, .local = l }); }
    // 体的位置在 fn 自己的模块里（经 ib 换算：b 的是调用方的模块）——覆盖率的区域、调试信息记在它的文件里（位置带着文件）
    const fbody = f.body.!;
    const inner = new_block(&ib, fbody.span);
    push_stmts(&ib, inner, fbody.data.block.stmts);
    // !void 走到末尾：结果是没错
    const whole = hir.Stmt{ .span = ib.at(fbody.span), .data = .{ .block = inner } };
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_ and !terminates(&whole)) {
        inner.stmts.push(
            b.al(),
            st(b, n.span, .{ .assign = .{
                .lhs = local_ref(b, pf.result.!, n.span),
                .rhs = mk(b, ret, n.span, .{ .err_wrap_ok = null })
            } })
        );
    }
    exit.body = st(&ib, fbody.span, .{ .block = inner });
    blk.stmts.push(b.al(), st(b, n.span, .{ .while_ = exit }));
    // fn 自己的体里、贴到这里才出的错：报在调用处（它自己的体另外按普通函数查过）
    retarget(b, errors_at_start.diags, func, n.span);
    // 一次都没展开的回调（fn 的体在调到它之前就出错了：占位实例里猜的类型参数）：LSP 时照样试查 lambda 的体
    for pb in pf.bodies.items {
        if (!pb.used and pb.node.data == .lambda) _ = lambda_untyped(b, pb.node, pb.node.data.lambda);
    }
    const value = if (pf.result) |r| local_ref(b, r, n.span)
        else mk(b, if (is_err(ret)) tt.error_t else ret, n.span, .undef);
    return stmt_expr(b, value.ty, n.span, blk, value);
}

const pasted = " can't be pasted here: ";

// first 以后报在 fn 的声明里的改报在调用处，说法前面说明是贴的时候出的
fn retarget(b: *Body, first: usize, func: *hir.Function, at: ast.Span) void {
    const fb = func.decl.body ?? return;
    const w = b.x.c.w;
    const to = b.at(at);
    for *d in w.diags.items[first..] {
        if (d.span.unit != func.unit or d.span.begin < func.decl.name_span.begin or d.span.end > fb.span.end) continue;
        d.span = to;
        // 一层层贴进来的（alloc_print 里的 try_alloc_print）：只留最外面、写在自己代码里的那个名字
        const why = if (d.message.index_of(pasted)) |i| d.message[i + pasted.len ..] else d.message;
        d.message = fmt.alloc_print(w.a, $"'{func.display}'{pasted}{why}");
    }
}

// 每次调用分别定参数类型，再按普通闭包检查和调用。return 和循环 始终属于 lambda。
fn paste_body(b: *Body, n: *ast.Node, pf: *Paste, pb: *PastedBody, args: []*ast.Node) *hir.Expr {
    const sig = pb.sig.data.function;
    if (args.len != sig.params.len) {
        rep(b, "S010", n.span, $"this takes {sig.params.len} arguments, got {args.len}");
        skip_args(b, args, sig.params);
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    const values = mem.alloc(b.al(), *hir.Expr, args.len);
    const params = mem.alloc(b.al(), *Type, args.len);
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
    const cv = mem.create(b.al(), hir.CallValue);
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
            const e = expr(b, value, null); // return f();（f 也是 void）：先算它再跳出去，同普通的函数
            if (is_err(e.ty) or e.ty.data == .void_ or e.ty.data == .noreturn)
                blk.stmts.push(b.al(), st(b, value.span, .{ .expr = e }))
            else rep(b, "S002", value.span, $"'{pf.func.display}' returns void; remove the value");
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
            blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, r, n.span), .rhs = x } }));
        }
    }
    blk.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = pf.exit } }));
    return st(b, n.span, .{ .block = blk });
}
