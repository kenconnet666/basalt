//*
调用：函数、方法（经值的自动取地址）、类型上的函数，参数的默认值，C 的变参。
调错了怎么说在 call_hints.bsl，泛型函数的实例在 generic_calls.bsl，lambda、调一个值、贴进来的在 lambdas.bsl。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import basalt.syntax.ast;
import .statements.{release_name};
import .copies;
import .dangling;
import .hir;
import .regions;
import .types;
import .spelling;
import .phrasebook;
import .whereabouts;
import .from_zig;
import .code_index;

// 调用查不下去（找不到函数、模块没读进来）：实参不查了，但里面用到的变量照样算用过（不连带报“没用过”）
pub fn call_failed(b: *Body, n: *ast.Node, c: ast.Call) *hir.Expr {
    for x in c.args { skip_expr(b, x); }
    return error_expr(b, n.span);
}

// 个数对不上的调用：实参照样各按自己那个参数的类型试查——正在写的调用总是缺几个，里面的名字要着色、要补全
pub fn skip_args(b: *Body, args: []const *ast.Node, params: []const *Type) void {
    for x, i in args, [0..) {
        mark_used_in(b, x);
        shadow_typed(b, x, if (i < params.len) params[i] else null);
    }
}

pub fn call(b: *Body, n: *ast.Node, c: ast.Call, expected: ?*Type) *hir.Expr {
    const quiet = b.quiet_stale;
    defer b.quiet_stale = quiet;
    b.wants = expected;
    if (c.callee.data is .field f and f.name in .{
        "free", "destroy", "deinit", "clear", "truncate", "len", "is_empty"
    })
        b.quiet_stale = true; // 放掉、清空、只问几个：不读里面存的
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
        if (misnamed_after_group(b, c.callee.data.field)) return error_expr(b, n.span);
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
                if (whereabouts.missing_import(b.x.c, b.at(c.callee.span), name, "function"))
                    return call_failed(b, n, c);
                if (print_elsewhere(b, n, c)) return call_failed(b, n, c); // printf("%d\n", n)
                if (library_call(b, n, c)) return call_failed(b, n, c); // isNaN(x)、btoa(s)
                if (phrasebook.function_elsewhere(b, n.span, c.callee.span, c.args, name)) return call_failed(b, n, c);
                // Vec(i32).init(a)、Map(K, V).init(a)：别的语言里的容器
                if (phrasebook.type_elsewhere(b.x.c, b.at(c.callee.span), b.at(n.span), name, c.args))
                    return call_failed(b, n, c);
                if (whereabouts.another_file(b.x.c, b.at(c.callee.span), name, "function")) return call_failed(b, n, c);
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
                const how = if (s.kind == .module) fmt.alloc_print(
                    b.al(), $": it's a module, what's in it is called '{name}.…(…)'"
                )
                    else "";
                rep(b, "S011", c.callee.span, $"'{name}' isn't a function{how}");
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
            if (found == null) if (generic_default(b, t, f.name)) |x| {
                const self_t = resolve_type(self_ctx(b, x.through.it, x.m.*, t), x.m.decl.params[0].ty);
                const self_arg = self_value(b, base, self_t, t, f.name_span, f.name) ?? return call_failed(b, n, c);
                return generic_call(b, n, x.m.decl, x.m.owner_unit, null, c, self_arg, x.through);
            };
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
            if (f.name in .{ "deinit", "to_owned_slice" } or func.releases) { // x.deinit()、@releases 的方法（t.join()）：S106 不管它了
                if (b.let_out(base)) |l| if (f.name == release_name(t) and b.defer_depth == 0) {
                    l.dropped = n.span;
                    l.drops += 1;
                };
            }
            if (f.name == "detach" and base.data == .local) base.data.local.let_go = true;
            const self_arg = self_value(
                b, base, sig.data.function.params[0], t, f.name_span, f.name
            ) ?? return call_failed(b, n, c);
            return call_direct(b, n, func, self_arg, c);
        },
        .enum_lit => |name| { // .make(…)：声明字面量，期望的类型里的函数（syntax.md 第 5.4 节）
            if (generic_maker(b, n, c, name, expected)) |made| return made;
            const func = decl_fn(b, c.callee, name, expected) ?? return call_failed(b, n, c);
            const cs = c.callee.span;
            if (cs.end > cs.begin + 1)
                code_index.index_fn_use(b.x.c, b.at(.{ .begin = cs.begin + 1, .end = cs.end }), func); // .from_ms(50) 的 from_ms
            return call_direct(b, n, func, null, c);
        },
        else => return call_value(b, n, check(b, c.callee, null), c.args), // f(x)：Fn / *fn 的值
    }
}

// .init(a, app)：期望的类型里叫这个的是泛型函数（类型参数、编译期参数靠实参定）；不是泛型的是 null，照平常的找
fn generic_maker(b: *Body, n: *ast.Node, c: ast.Call, name: []const u8, expected: ?*Type) ?*hir.Expr {
    const t = decl_target(expected) ?? return null;
    const nd = t.named().!;
    named_ready(b.x.c.w, t);
    const gf = nd.generic_fns.get(name) ?? return null;
    if (has_self(gf) or nd.unit != b.x.c.unit and !gf.is_pub) return null;
    const at = b.at(.{ .begin = c.callee.span.begin + 1, .end = c.callee.span.end });
    if (b.x.c.w.opts.index != null)
        code_index.index_builtin(
            b.x.c, at, fmt.alloc_print(b.al(), $"fn {nd.display}.{gf.name}"), .method,
            b.x.c.at_unit(nd.unit, gf.name_span)
        );
    const made = generic_call(b, n, gf, nd.unit, t, c, null);
    if (is_err(made.ty) or yields(made.ty, t)) return made;
    rep(b, "S012", c.callee.span, $"'{tname(b, t)}.{name}' gives {tname(b, made.ty)} here, not {tname(b, t)}");
    return error_expr(b, n.span);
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

// 内建类型的方法的接收者：切片、数原样；指向它们的一层指针取里面的（for *x in names 的 x.trim()，同经指针调结构体的方法）；
// 指向数组的指针、能取地址的数组变成整个数组的切片；别的不是
pub fn builtin_receiver(b: *Body, base: *hir.Expr, at: ast.Span) ?*hir.Expr {
    const tt = b.tt();
    switch (base.ty.data) {
        .slice => return base,
        .enum_ => return if (flags_enum(base.ty)) base else null,
        .int, .float, .decimal => return if (base.ty.is_untyped()) null else base, // 数：x.clamp(lo, hi)（没定类型的字面量先写 as）
        .pointer => |p| {
            if (!p.many and p.elem.data in .{ .slice, .int, .float, .decimal })
                return mk_at(b, p.elem, base.span, .{ .deref = base });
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
pub fn like_params(b: *Body, a: *ast.Node, params: []*Type, who: []const u8) *hir.Expr {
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
pub fn given_away(b: *Body, func: *const hir.Function, args: []*hir.Expr) []*hir.Expr {
    if (func.releases and func.owner == null) for x in args { _ = b.let_out(x); };
    return args;
}

// 向量、矩阵没有自己的函数：照写的那句在这里怎么写
fn vector_function(b: *Body, t: *Type, f: ast.FieldExpr, c: ast.Call) ?[]const u8 {
    const v = if (t.data is .vector x) x else return null;
    const texts = mem.alloc(b.al(), []const u8, c.args.len);
    for *out, x in texts, c.args { out.* = n_text(b, x.span); }
    const square: usize = if (v.rows == 0 or v.rows * v.rows != v.len) 0 else v.rows as usize;
    return phrasebook.on_vector_type(b.al(), f.name, n_text(b, f.base.span), square, texts);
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
        } else if ((t.is_int() or t.is_float() or t.data == .decimal) and spelling.parses(f.name)) { // f64.parse(s)、i32.from_str(s)
            const ty = tname(b, t);
            const cx = b.x.c;
            const arg = if (c.args.len != 0) cx.span_text(b.at(c.args[0].span)) else "s";
            const new = if (t.is_int()) fmt.alloc_print(b.al(), $"fmt.parse_int({ty}, {arg}, 10)")
                else fmt.alloc_print(b.al(), $"fmt.parse_{if (t.is_float()) "float" else "decimal"}({ty}, {arg})");
            rep(b, "S012", f.name_span, $"{ty} has no function '{f.name}': write 'try {new}' (import std.core.fmt)");
            if (c.args.len == 1) cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        } else if (vector_function(b, t, f, c)) |new| { // Mat4.identity()、Mat3.from_cols(x, y, z)
            rep(b, "S012", f.name_span, $"{tname(b, t)} has no function '{f.name}': write '{new}'");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        } else if (t.data == .enum_
                and (spelling.parses(f.name) or f.name in .{ "from_name", "find", "lookup", "by_name", "fromName" })) { // Color.parse(s)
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
        } else if (f.name in .{ "init", "new", "create", "make", "open", "of", "from" }
                and spelling.makers(b, t).len != 0) {
            // io.TempDir.init(a)：造它的另有名字
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': what makes one is {spelling.makers(b, t)}"
            );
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

// 泛型类型实例的方法第一次在哪里用（调、当值传）、谁用的（方法体里报错时附注指到这里，再一层层往外：note_made_chain）
pub fn note_first_call(b: *Body, func: *hir.Function, at: ast.Span) void {
    if (func.owner == null or b.x.c.w.first_call.contains(func)) return;
    b.x.c.w.first_call.put(b.al(), func, b.used_at(at));
    if (func.made_in != null) return;
    var up = b.func; // 头一次用它的就是它自己（递归）、或者它造出来的：不记，这条链不能绕回来
    while (up) |f| : (up = f.made_in) { if (f == func) return; }
    func.made_in = b.func;
    func.moot = b.ct_error_mark != null;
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
    whereabouts.pub_fix(b.x.c, name, .{ .unit, .begin = decl.begin, .end = decl.end });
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
            rep(b, "S009", at, $"'{what}' takes *{shown} but this is a *const pointer{copies.held_still(b, base)}");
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
        if (root.data == .local) if (pointing(b, root.data.local)) |own| {
            rep(
                b, "S009", at,
                $"'{what}' changes self (takes *{shown}), and '{root.data.local.name}' is a copy: to change the one it came from point at it, '{own}'; to change just the copy declare it with 'var'"
            );
            return null;
        };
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
pub fn text_items(b: *Body, t: *Type) bool {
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
    deprecated_use(b.x.c, deprecated_in(func.decl.attrs), func.decl.name, b.at(c.callee.span), func.unit);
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
pub fn loop_captures(
    b: *Body, n: *ast.Node, func: *hir.Function, args: []const *hir.Expr, written: []const *ast.Node
) void {
    if (b.loops.items.len == 0) return;
    // 上下文里的地址每一转都一样：进函数时填一次。在循环里重写的话，和上一转起的线程正读着的是一处竞争（ThreadSanitizer 会报）
    for e in args { if (context_of(e)) |l| l.early = true; }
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

// 交过去的 lambda 的上下文：当场写的，或者先放在一个 const 里的
fn context_of(e: *hir.Expr) ?*hir.Local {
    const from = if (e.data is .local l) l.init ?? return null else e;
    const ctx = (closure_in(from) ?? return null).ctx ?? return null;
    return if (ctx.data is .addr_of x) place_local(x) else null;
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

// 第 k 个参数收到的实参 a。整个的类型不对时附一句是哪个参数：光说“要 u32、给了 bool”，几个参数的数不清是哪个
pub fn argument(b: *Body, a: *ast.Node, pt: *Type, func: *const hir.Function, k: usize, last: bool = false) *hir.Expr {
    const w = b.x.c.w;
    const mark = w.diags.items.len;
    const e = expr(b, a, pt);
    if (param_at(func, k)) |p| if (p.checked) |f| if (w.diags.items.len == mark) check_known(b, f, e, a);
    if (w.diags.items.len != mark + 1 or k >= func.decl.params.len) return e;
    const d = &w.diags.items[mark];
    const p = &func.decl.params[k];
    if (d.code == "S019" and a.data == .istring and !w.in_library(func.unit)) // 自己写的 say(line: []const u8)：改成收插值的，不用先拼好
        b.x.c.note(
            .{ .unit = func.unit, .begin = p.span.begin, .end = p.span.end },
            fmt.alloc_print(
                b.al(),
                $"or let '{func.decl.name}' take it as it is, built when it's written out: '{p.name}: fmt.Interp' (import std.core.fmt)"
            )
        );
    if (d.code != "S002" or d.span.begin != a.span.begin or d.span.end != a.span.end or p.name.len == 0) return e;
    // math.degrees(x)，x 是 f64：模块里直接的名字是 f32 的那一份
    const shown = types.brief(b.al(), func.display);
    const wide = if (shown.starts_with("Math(f32).") and d.message.contains("f64"))
        fmt.alloc_print(b.al(), $" (math's own names are the f32 ones; for f64 it's 'math.F64.{func.decl.name}')")
        else "";
    // Duration.from_secs(0.5)：旁边有收小数的那一份（from_secs_f64）就说它，照 as 转的话小数丢了
    if (pt.is_int() and d.message.ends_with("(convert with 'as')")) {
        const other = fmt.alloc_print(b.al(), $"{func.decl.name}_f64");
        const there = if (func.owner) |t| method_of(w, t, other) != null
            else func.unit as usize < w.mods.len and exports(&w.mods[func.unit], other) != null;
        if (there) d.message = fmt.alloc_print(
            b.al(),
            $"{d.message[0 .. d.message.len - "(convert with 'as')".len]}('{other}' takes one with a fraction; 'as' would drop it)"
        );
    }
    b.x.c.note(
        .{ .unit = func.unit, .begin = p.span.begin, .end = p.span.end },
        fmt.alloc_print(b.al(), $"it's for the parameter '{p.name}' of '{shown}'{wide}")
    );
    if (last) skipped_defaults(b, a, func, k);
    // t.format("%Y-%m-%d")：format 是往 Writer 里写的那个
    if (func.decl.name == "format" and a.data is .string_lit s and tname(b, pt).ends_with("Writer")) {
        const own = date_pattern(b, s) ?? "yyyy-MM-dd";
        b.x.c.note(d.span, if (func.owner != null and method_of(w, func.owner, "to_text") != null)
            fmt.alloc_print(b.al(), $"a layout of your own goes to 'to_text': 't.to_text(a, \"{own}\")'")
            else fmt.alloc_print(b.al(), $"'format' writes the value into a Writer, '{{x}}' in a string calls it"));
    }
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

// 写的第 k 个参数：实例的 params 里没有编译期的那几个（不传），按名字找
pub fn param_at(func: *const hir.Function, k: usize) ?*hir.Local {
    if (func.params.len == func.decl.params.len) return if (k < func.params.len) func.params[k] else null;
    if (k >= func.decl.params.len) return null;
    for l in func.params { if (l.name == func.decl.params[k].name) return l; }
    return null;
}

/// 给 @checked(f) 的参数的实参，编译期就知道时当场拿它跑 f：说得出哪里不对就是错误，不等到运行时；
// 不知道、f 编译期跑不了的照旧
pub fn check_known(b: *Body, f: *hir.Function, e: *hir.Expr, a: *ast.Node) void {
    if (b.fails_anyway) return;
    const v = ct_value(b, e);
    if (!is_constant(v)) return;
    const args = mem.dupe(b.al(), *hir.Expr, &.{v});
    const run = mk(b, f.ty.!.data.function.ret, a.span, .{ .call = .{ .callee = f, .args } });
    const said = ct_eval(b, run, b.at(a.span), true) ?? return;
    if (said.data is .opt_wrap x) if (x.data is .str s) rep(b, "S035", a.span, $"{s}");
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
        // seq.of(xs).count(|x| => x > 1)：按条件数的是 count_where
        if (func.decl.name == "count" and args.len == 1 and args[0].data == .lambda and n.data == .call)
            if (n.data.call.callee.data is .field f) if (func.owner) |own| if (own.named().!.methods
                    .contains("count_where")) {
                const new = fmt.alloc_print(b.al(), $"{n_text(b, f.base.span)}.count_where({n_text(b, args[0].span)})");
                rep(b, "S010", n.span, $"'count' counts them all; the ones that fit a test: '{new}'");
                fix(b, "write 'count_where'", n.span, new);
                skip_args(b, args, params[first..]);
                return error_expr(b, n.span);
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
        if (not_an_allocator(b, a, params[first + i], func, first + i)) {
            skip_args(b, args[i + 1 ..], params[#min(first + i + 1, params.len)..]);
            return error_expr(b, n.span);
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
    dangling.after_call(b, func, out.items, n.span);
    regions.shared_between_threads(b, func, out.items, n.span);
    regions.note_given(b, func, out.items);
    return ct_only_result(
        b,
        keeps_queries(
            b,
            mk(b, sig.data.function.ret, n.span, .{ .call = .{
                .callee = func,
                .args = given_away(b, func, out.to_owned_slice())
            } })
        ),
        n.span
    );
}

// PriorityQueue(T).init(a)：别处都先给分配器，这里不收。报了是 true
fn not_an_allocator(b: *Body, a: *ast.Node, want: *Type, func: *hir.Function, i: usize) bool {
    if (a.data != .ident or i >= func.decl.params.len or func.decl.params[i].value == null) return false;
    const memory = mem_allocator(b.x.c.w) ?? return false;
    if (want == memory) return false;
    const given = check(b, a, null);
    if (given.ty != memory) return false;
    rep(
        b, "S010", a.span,
        $"'{types.brief(b.al(), func.display)}' doesn't take an allocator: leave it out, the methods that need memory take one"
    );
    return true;
}

// 返回只在编译期有的类型（type、含 type 字段的结构体、#fields 的项……）的函数不生成机器码：运行时的代码里调它，
// 这一次调用就在编译期算（同写了 comptime f(…)），算不了报错——不然生成的代码引用一个不存在的函数
pub fn ct_only_result(b: *Body, e: *hir.Expr, at: ast.Span) *hir.Expr {
    const always = if (e.data is .call c) c.callee.decl.is_comptime else false;
    // 编译期的代码里调 comptime fn：实参已经是常量的当场算（const fs = fields_in(text); 接着 [fs.len]T 要用）
    if (always and at_compile_time(b)) return ct_eval(b, e, b.at(at), true) ?? e;
    if ((!types.comptime_only(e.ty) and !always) or at_compile_time(b)) return e;
    return ct_eval(b, e, b.at(at), false) ?? error_expr(b, at);
}

// 交给 C 的 ... 的实参：照 C 的默认提升（不到 32 位的整数和 bool 变 i32 / u32、f32 变 f64、没写类型的整数是 i32、浮点是 f64；
// f16 / bf16 也变 f64（自己定的：C 里 _Float16 不提升，但 printf 这些只认 double，提了才对得上）、f80 / f128 照原样）；
// 只收数和指针（结构体、切片这些经 ... 传不对，syntax.md 第 17.2 节）
pub fn c_vararg(b: *Body, n: *ast.Node) *hir.Expr {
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
pub fn call_default(b: *Body, func: *hir.Function, ri: usize, di: usize, at: ast.Span) ?*hir.Expr {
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

// std.core.mem 的 Allocator（接口）；没 import 时是空的
pub fn mem_allocator(w: *World) ?*Type {
    const s = std_decl(w, "std.core.mem", "Allocator") ?? return null;
    const t = s.ty ?? return null;
    return if (s.kind == .type and t.data == .interface_) t else null;
}
