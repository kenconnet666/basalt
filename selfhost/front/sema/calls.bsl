//*
调用：直接调和方法、默认值，泛型函数的实例，
lambda、函数当值、调一个值，贴进来的 fn 和回调。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .guesses;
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
            if (bound(b.x, name)) |v| { // 泛型的绑定（类型、编译期的值）不能调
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
                if (spelling.function_elsewhere(b, n.span, c.callee.span, c.args, name)) return call_failed(b, n, c);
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
                // Size(1, 2)（别的语言里的构造）：个数和字段对得上的说出配上字段名的样子，带改法
                const t = as_type_name(b.ctx(), c.callee);
                const inner = if (t) |x| by_field_name(b, x, c.args) else null;
                if (t != null and t.data == .enum_ and c.args.len == 1) { // Color(1)：数变成枚举写 as
                    const arg = b.x.c.span_text(b.at(c.args[0].span));
                    const new = fmt.alloc_print(b.al(), $"{arg} as {name}");
                    rep(b, "S011", c.callee.span, $"'{name}' is an enum: a number becomes one with 'as' ('{new}')");
                    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
                } else if (inner) |named| {
                    const new = fmt.alloc_print(b.al(), $"{name}{{ {named} }}");
                    rep(b, "S011", c.callee.span, $"'{name}' is a type; initialize it with '{new}'");
                    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
                } else {
                    rep(b, "S011", c.callee.span, $"'{name}' is a type; initialize it with '{name}{{ … }}'");
                }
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
                    if (!from_zig.zig_call(b, n, c)) _ = module_member(b.x, m, f.base, f.name, f.name_span, false);
                    return call_failed(b, n, c);
                };
                if (s.kind == .type) {
                    rep(
                        b, "S011", c.callee.span,
                        $"'{f.name}' is a type; initialize it with '{n_text(b, f.base.span)}.{f.name}{{ … }}'"
                    );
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
            if (as_type_name(b.ctx(), f.base)) |t| return static_call(b, n, t, f, c);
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
                    not_pub(b, c.callee.span, fmt.alloc_print(b.al(), $"{nd.display}.{f.name}"), nd.unit, gf.name_span);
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
            var found: ?*hir.Function = if (nd0 != null) method_of(b.x.c.w, t, f.name) else null;
            if (found == null) found = default_for(b, t, f.name); // 接口的默认实现（在默认实现里、或者 where 约束了这个类型）
            if (found == null and (nd0 == null or flags_enum(base.ty))) { // 内建的类型（切片、数组、字符串）：std 给它挂的方法，接收者当第一个实参
                if (call_builtin_method(b, n, c, base, f.base.span, f.name)) |result| return result;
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

// base（类型 t，指针的是指着的那个）上没有方法 f：别的语言里的叫法、差的一层、拼错了……说清，能换的带改法
fn no_method(b: *Body, n: *ast.Node, c: ast.Call, f: ast.FieldExpr, base: *hir.Expr, t: *Type) void {
    // 切片上的方法来自 std（std.core.text.str、std.core.collections.slice）：程序一个 std.core 的模块都没 import 时它们不在
    const no_std = (base.ty.data == .slice
        and std_decl(b.x.c.w, "std.core.collections.slice", "contains") == null) or
        ((base.ty.data == .int or base.ty.data == .float)
            and !base.ty.is_untyped()
            and std_decl(b.x.c.w, "std.core.math.num", "clamp") == null);
    const hint = if (no_std) " (methods on numbers, slices and strings come from std: import any std.core module)"
        else "";
    if (called_later(b, base.ty, f)) { // testing.allocator.free(x)：少了调它的括号
    } else if (unwrap_elsewhere(b, n, base, f, c)) { // unwrap()、unwrap_or(x)、is_some()……：这里是运算符
    } else if (base.ty.data == .optional) { // 可空的值、可能出错的值上调方法：差的是先取出里面的值（同取字段时的说法）
        rep(
            b, "S002", f.name_span,
            $"this is {tname(b, base.ty)}: write '?.{f.name}(…)' (null when it's empty) or '.!.{f.name}(…)'"
        );
        offer_unwrap(b, base.ty, f.name, f.name_span);
    } else if (base.ty.data == .error_union) {
        rep(b, "S002", f.name_span, $"{wrapped_error(b, base.ty, f.name)}");
        offer_unwrap(b, base.ty, f.name, f.name_span);
    } else if (through_pointer(b, base.ty, f.name, f.name_span, true)) { // 指着切片、指针的指针：先写 .*
    } else if (spelling.written_here(t, f.name)) |how| { // 别的语言里是方法、这里是另一种写法的
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {how}");
        const at = b.at(f.name_span);
        if (how.starts_with("one byte") and c.args.len == 0) if (spelling.ascii_name(f.name)) |own| {
            // c.is_digit() → ascii.is_digit(c)
            const new = fmt.alloc_print(b.al(), $"ascii.{own}({b.x.c.span_text(b.at(f.base.span))})");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        };
        if (how.starts_with("chains start")) chain_from(b, &f, "seq.items(");
        if (how.starts_with("math on a number") and builtin_named(f.name) != null) { // x.pow(2) → #pow(x, 2)
            const rest = if (c.args.len == 0) ""
                else fmt.alloc_print(
                    b.al(),
                    $", {b.x.c.span_text(b.at(.{ .begin = c.args[0].span.begin, .end = c.args[^1].span.end }))}"
                );
            const new = fmt.alloc_print(b.al(), $"#{f.name}({b.x.c.span_text(b.at(f.base.span))}{rest})");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        }
        if (how.starts_with("loop over it as it is") and c.args.len == 0) drop_iter(b, n, &f);
        if (how.starts_with("the length") and c.args.len == 0) // xs.length() → xs.len
            b.x.c.fix(
                "write '.len'",
                .{ .unit = at.unit, .begin = at.begin, .end = b.at(n.span).end },
                "len"
            );
    } else if (spelling.on_iterator(t, f.name)) |how| {
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {how}");
        chain_from(b, &f, "seq.of(");
    } else if (spelling.written_on_map(tname(b, t), f.name)) |how| {
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {how}");
        entry_to_get_or_put(b, n, &f, c);
        if (f.name == "iterator" and method_of_any(b, t, "iter"))
            b.x.c.fix("change to 'iter'", b.at(f.name_span), "iter");
    } else if (spelling.function_not_method(b.x.c, b.at(f.name_span), t, f.name)) |x| {
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {x.how}");
        var it = x;
        it.by_ref = x.by_ref and base.ty.data != .pointer; // 手里已经是指针的不用再取地址
        spelling.offer_function(b.x.c, n, &f, &it, c.args.len);
    } else if (!on_items(b, t, f, true)) {
        const like = spelling.of_member(b.x.c, t, f.name, false);
        if (like.len != 0 or !on_items(b, t, f, false))
            spelling.rep_like(
                b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}'{hint}", f.name, like
            );
    }
}

// 点前面的是个没有参数的函数（testing.allocator.free(x)、self.name.len()）：要的是它的结果，先调它
fn called_later(b: *Body, t: *const Type, f: ast.FieldExpr) bool {
    const sig = switch (t.data) {
        .function => t,
        .closure => |x| x,
        .pointer => |p| if (p.elem.data == .function) p.elem as *const Type else return false,
        else => return false,
    };
    if (sig.data.function.params.len != 0) return false;
    const base = n_text(b, f.base.span);
    rep(b, "S012", f.name_span, $"'{base}' is a function: call it first, '{base}().{f.name}'");
    const at = b.at(.{ .begin = f.base.span.end, .end = f.base.span.end });
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{base}()'"), at, "()");
    return true;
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

// List 这样把元素放在 items（一段切片）里的类型上没有方法 f、切片上有（xs.contains(1)、xs.sort()）或者另有写法（xs.first()）：
// 说写在 .items 上；名字对得上的带改法。chains：只认链式的那几个名字（map、filter……），它们排在“这个类型上最像的名字”前面——
// xs.map(…) 原来说 did you mean 'cap'
fn on_items(b: *Body, t: *Type, f: ast.FieldExpr, chains: bool) bool {
    if (!items_field(t)) return false;
    const si = t.data.struct_;
    const items = si.fields.items[si.field_index("items").!].ty;
    const how = spelling.written_here(items, f.name);
    var chain = false;
    if (how) |h| chain = h.starts_with("chains") and builtin_method(b, items, f.name) == null;
    if (chains and !chain) return false;
    var name = if (chain) "" else f.name;
    if (!chain and builtin_method(b, items, name) == null) name = spelling.of_member(b.x.c, items, f.name, false);
    if (name.len != 0 and builtin_method(b, items, name) != null) {
        rep(
            b, "S012", f.name_span,
            $"{tname(b, t)} has no method '{f.name}': its elements are in '.items' (a slice), write '.items.{name}(…)'"
        );
        const new = fmt.alloc_print(b.al(), $"items.{name}");
        const title = fmt.alloc_print(b.al(), $"write '.{new}'");
        if (name == f.name) fix(b, title, f.name_span, new) else b.x.c.guess(title, b.at(f.name_span), new);
        return true;
    }
    const h = how ?? return false;
    rep(
        b, "S012", f.name_span,
        $"{tname(b, t)} has no method '{f.name}': its elements are in '.items' (a slice 'xs'), where {h}"
    );
    return true;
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
        if (s.kind == .fn_ and s.is_pub) return s;
    }
    return null;
}

// 结构体的字段都有默认值（T{} 就能写）
fn all_defaults(t: *const Type) bool {
    if (t.data != .struct_) return false;
    for f in t.data.struct_.fields.items { if (f.default == null and f.late == 0) return false; }
    return true;
}

// 类型上的函数 Vec2.len(…)：self 也要自己传；Shape.area(&x)：接口的方法对具体的类型调
fn static_call(b: *Body, n: *ast.Node, t: *Type, f: ast.FieldExpr, c: ast.Call) *hir.Expr {
    if (t.data == .interface_) return iface_static_call(b, n, t.data.interface_, f, c);
    if (t.named()) |nd| {
        if (nd.generic_fns.get(f.name)) |gf| return generic_call(b, n, gf, nd.unit, t, c, null);
    }
    const func = (if (t.named() != null) method_of(b.x.c.w, t, f.name) else null);
    if (func == null) {
        if (is_err(t)) { // 类型报过错的不再连带
        } else if ((f.name == "init" or f.name == "new" or f.name == "create") and all_defaults(t)) {
            // T.init()：没有这个函数、字段都有默认值——空的字面量就是
            rep(
                b, "S012", f.name_span,
                $"{tname(b, t)} has no function '{f.name}': every field has a default, so start from '{tname(b, t)}{{}}' (or '.{{}}' where the type is known)"
            );
            fix(b, "write '{}'", .{ .begin = f.base.span.end, .end = n.span.end }, "{}");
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
        } else {
            spelling.rep_like(
                b, "S012", f.name_span, $"{tname(b, t)} has no function \'{f.name}'", f.name,
                spelling.of_member(b.x.c, t, f.name, true)
            );
        }
        code_index.index_guessed_member(b, f.name_span, t, f.name, .function); // Ops.rows(…)：类型参数上的函数
        return call_failed(b, n, c);
    }
    return call_direct(b, n, func, null, c);
}

// recv.name(args…)：按名字调方法（self 自动取地址同 x.f()），给 for 的迭代器、查询用；没有这个方法报 S012、给 null
pub fn method_call(b: *Body, recv: *hir.Expr, name: []const u8, args: []const *hir.Expr, at: ast.Span) ?*hir.Expr {
    var t = recv.ty;
    if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
    const func = method_of(b.x.c.w, t, name);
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

// S017：不是 pub 的，附注指到声明
fn not_pub(b: *Body, at: ast.Span, display: []const u8, unit: u32, decl: ast.Span) void {
    rep(b, "S017", at, $"'{display}' is not pub");
    b.x.c.note(.{ .unit, .begin = decl.begin, .end = decl.end }, "declared here");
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
            $"'{what}' changes self (takes *{shown}), and this is a temporary value: the change would be lost; store it in a variable first"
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
        rep(b, "S009", at, $"'{what}' changes self (takes *{shown}); declare the variable with 'var'");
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

// io.println("%d items", n)、io.print("{} items", .{n})（别的语言的格式串）：这里的值写在文本里面。
// 占位（%d、%s、%f……、{}、{d:.2}、{:>8}）和后面的值一一对得上时带改法。值可以是一个个参数，也可以是 Zig 的一个元组
fn format_call(b: *Body, n: *ast.Node, func: *const hir.Function, c: ast.Call) bool {
    var k: usize = 0; // 格式串是第几个：fmt.alloc_print(a, "…", …) 前面还有分配器
    while (k < c.args.len and c.args[k].data != .string_lit) k += 1;
    if (k > 1 or c.args.len < k + 2) return false;
    const cx = b.x.c;
    rep(
        b, "S010", n.span,
        $"'{func.display}' takes one text, with the values written inside it: '$\"n = {{n}}\"' (not a format and its arguments)"
    );
    var given = List(*ast.Node).init(b.al());
    defer given.deinit();
    if (c.args.len == k + 2 and c.args[k + 1].data is .anon_init items) {
        for it in items {
            if (it.name.len != 0) return true;
            given.push(it.value);
        }
    } else given.append_slice(c.args[k + 1 ..]);
    const raw = cx.span_text(b.at(c.args[k].span));
    if (raw.len < 2 or raw[0] != '"' or raw[^1] != '"') return true;
    const inner = raw[1 .. raw.len - 1];
    var out = List(u8).init(b.al());
    defer out.deinit();
    out.append_slice(if (given.items.len == 0) "\"" else "$\"");
    var next: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        const rest = inner[i..];
        if (rest[0] == '\\') { // 转义照原样留着
            out.append_slice(rest[0..#min(2, rest.len)]);
            i += 2;
            continue;
        }
        if (rest.starts_with("{{") or rest.starts_with("}}")) { // 花括号自己；没有值的话不是插值，写一个就行
            out.append_slice(rest[0..if (given.items.len == 0) 1 else 2]);
            i += 2;
            continue;
        }
        var spec: []const u8 = "";
        var before: []const u8 = "";
        var width: usize = 0;
        if (rest[0] == '{') {
            const end = rest.index_of("}") ?? return true;
            if (!brace_spec(b, rest[1..end], &before, &spec)) return true;
            width = end + 1;
        } else if (rest[0] == '%') {
            width = format_spec(rest);
            if (width == 0) return true;
        } else if (rest[0] == '}') {
            return true;
        } else {
            out.push(rest[0]);
            i += 1;
            continue;
        }
        if (next >= given.items.len) return true;
        const value = given.items[next];
        const text = cx.span_text(b.at(value.span));
        next += 1;
        i += width;
        const plain = value.data == .string_lit and spec.len == 0 and text.len >= 2 and text[0] == '"';
        if (plain) { // 文本的值直接写进去（里面有要转义的、花括号的不敢动）
            for x in text[1 .. text.len - 1] { if (x in .{ '\\', '{', '}', '"' }) return true; }
            out.append_slice(text[1 .. text.len - 1]);
        } else out.append_slice(fmt.alloc_print(b.al(), $"{before}{{{text}{if (spec.len == 0) "" else ":"}{spec}}}"));
    }
    if (next != given.items.len) return true;
    out.push('"');
    const new = mem.dupe(b.al(), u8, out.items);
    const whole = ast.Span{ .begin = c.args[k].span.begin, .end = c.args[^1].span.end };
    cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(whole), new);
    return true;
}

// {} 里面写的：Zig 的 d、s、any、x、d:.2、x:0>8，Rust 的 :?、:>8、:#x。换成这里的格式，写在前面的 0x 另给；认不出的给 false
fn brace_spec(b: *Body, s: []const u8, before: *[]const u8, spec: *[]const u8) bool {
    const colon = s.index_of(":");
    const kind = if (colon) |k| s[0..k] else s;
    var rest = if (colon) |k| s[k + 1 ..] else "";
    const tail = switch (kind) {
        "", "d", "s" => "", "any", "?" => "?", "x", "X", "b", "o", "c" => kind, "u" => "c",
        else => return false
    };
    if (rest.index_of("#")) |k| { // {:#x}、{:#?}
        if (k + 2 != rest.len or rest[^1] not in .{ 'x', 'X', 'b', 'o', '?' }) return false;
        before.* = switch (rest[^1]) { 'b' => "0b", 'o' => "0o", '?' => "", else => "0x" };
        rest = fmt.alloc_print(b.al(), $"{rest[0..k]}{rest[k + 1 ..]}");
    }
    if (tail == "?" and rest.len != 0) return false;
    spec.* = fmt.alloc_print(b.al(), $"{rest}{tail}");
    return true;
}

// s 以 % 开头：是 printf 的一个简单占位（%d %i %u %s %f %g %x %c %p，前面可以有 l、ll、z、h）时它占几个字节，不是给 0
fn format_spec(s: []const u8) usize {
    var i: usize = 1;
    while (i < s.len and (s[i] == 'l' or s[i] == 'z' or s[i] == 'h')) i += 1;
    if (i >= s.len) return 0;
    for ch in "diusfgxcp" { if (s[i] == ch) return i + 1; }
    return 0;
}

// Rust / Java / C++ 里在可空的值、可能出错的值上调的方法（unwrap、expect、unwrap_or、is_some、is_none、is_ok……）：这里是运算符。
// 是的话说这里怎么写（换得过去的带改法：整个调用换掉；换成二元运算、又夹在别的式子中间时套上括号），给 true
fn unwrap_elsewhere(b: *Body, n: *ast.Node, base: *hir.Expr, f: ast.FieldExpr, c: ast.Call) bool {
    const opt = base.ty.data == .optional;
    if (!opt and base.ty.data != .error_union) return false;
    const cx = b.x.c;
    const recv = cx.span_text(b.at(f.base.span));
    const arg = if (c.args.len == 1) cx.span_text(b.at(c.args[0].span)) else "";
    var how: []const u8 = "";
    var new: []const u8 = "";
    var binary = true;
    switch (f.name) {
        "unwrap", "expect", "orElseThrow", "value" => {
            how = "taking the value out is written '.!' (it panics when there is none)";
            new = fmt.alloc_print(b.al(), $"{recv}.!");
            binary = false;
        },
        "unwrap_or", "orElse", "value_or", "getOrElse", "or_else" => {
            how = if (opt) "a value to use when it's null is written with '??': 'x ?? other'"
                else "a value to use instead of the error is written with 'catch': 'f() catch other'";
            if (arg.len != 0) new = fmt.alloc_print(b.al(), $"{recv} {if (opt) "??" else "catch"} {arg}");
        },
        "is_some", "isSome", "isPresent", "has_value", "is_ok", "isOk" => {
            if (opt) {
                how = "whether there is a value is a comparison with null: 'x != null'";
                new = fmt.alloc_print(b.al(), $"{recv} != null");
            }
        },
        "is_none", "isNone", "isEmpty", "is_err", "isErr" => {
            if (opt) {
                how = "whether it's empty is a comparison with null: 'x == null'";
                new = fmt.alloc_print(b.al(), $"{recv} == null");
            }
        },
        else => return false,
    }
    if (how.len == 0) // !T 上的 is_ok / is_err
        how = "whether it failed is found by handling it: 'f() catch |e| { … }', or 'if (f()) |v| { … } else |e| { … }'";
    rep(b, "S002", f.name_span, $"this is {tname(b, base.ty)}: {how}");
    if (new.len == 0) return true;
    // 换成二元运算时：两边紧挨着 = ( , ; ) return 的不用括号，夹在别的式子中间的套上
    const at = b.at(n.span);
    if (binary and at.unit < cx.w.prog.units.items.len) {
        const text = cx.w.prog.units.items[at.unit].text;
        const before = text[0..at.begin].trim_end();
        var after = at.end as usize;
        while (after < text.len and text[after] == ' ') after += 1;
        const opens = before.ends_with("=")
            or before.ends_with("(")
            or before.ends_with(",")
            or before.ends_with("return");
        const closes = after < text.len and (text[after] == ';' or text[after] == ')' or text[after] == ',');
        if (!opens or !closes) new = fmt.alloc_print(b.al(), $"({new})");
    }
    cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
    return true;
}

// 参数个数不对时接在后面的半句：参数都叫什么（m.put("a", 1) 少了头一个 a）。first：前面不用写的（self）有几个
fn param_names(b: *Body, ps: []const ast.Param, first: usize, got: usize) []const u8 {
    if (ps.len <= first) return "";
    // io.read_file(a, path)、process.run(a, …)：少的多半是最前面那个 Io
    const t = ps[first].ty;
    const io_first = if (t) |x| (switch (x.data) { .ident => |n| n, .field => |f| f.name, else => "" }) == "Io"
        else false;
    var needed: usize = 0;
    for p in ps[first..] { if (p.value == null) needed += 1; }
    const where = if (io_first and got < needed)
        fmt.alloc_print(b.al(), $"; '{ps[first].name}' says how it waits: pass 'io.blocking()' first") else "";
    var names: []const u8 = "";
    for p in ps[first..] {
        if (p.name.len == 0) return "";
        names = if (names.len == 0) p.name else fmt.alloc_print(b.al(), $"{names}, {p.name}");
    }
    return fmt.alloc_print(b.al(), $": its parameters are ({names}){where}");
}

// seq.items(xs).reduce(0, f)、JavaScript 的 reduce(f, 0)：带初值的是 fold(0, f)
fn reduce_to_fold(b: *Body, n: *ast.Node, func: *const hir.Function, args: []const *ast.Node) void {
    if (func.decl.name != "reduce" or args.len != 2 or !func.display.starts_with("Seq(") or n.data != .call) return;
    const callee = if (n.data.call.callee.data is .field x) x else return;
    const first: usize = if (args[0].data == .lambda) 1 else 0; // 初值是哪个
    const start = b.x.c.span_text(b.at(args[first].span));
    const f = b.x.c.span_text(b.at(args[1 - first].span));
    const new = fmt.alloc_print(b.al(), $"fold({start}, {f})");
    fix(
        b, fmt.alloc_print(b.al(), $"write '{new}'"), .{ .begin = callee.name_span.begin, .end = n.span.end }, new
    );
}

// 个数差一个、差的是分配器（m.put("a", 1) 少了头一个；PriorityQueue(T).init(a, less) 多了头一个）：带上改法。
// 少的从看得见的里挑：Allocator 类型的局部变量，或者 self 里这样的字段
fn offer_allocator(b: *Body, n: *ast.Node, func: *hir.Function, args: []*ast.Node, first: usize, want: usize) void {
    // io.read_file(a, path)：少的是最前面那个 Io
    if (args.len + 1 == want and args.len != 0 and first < func.decl.params.len) if (func.decl.params[first].ty) |t| {
        const word = switch (t.data) { .ident => |x| x, .field => |f| f.name, else => "" };
        if (word == "Io")
            return fix(
                b, "pass 'io.blocking()' first", .{ .begin = args[0].span.begin, .end = args[0].span.begin },
                "io.blocking(), "
            );
    };
    const alloc = mem_allocator(b.x.c.w) ?? return;
    const params = func.ty.!.data.function.params;
    if (n.data != .call or n.data.call.args.len != args.len) return;
    if (args.len == 0) { // q.deinit()：括号里填上
        if (want != 1 or params[first] != alloc) return;
        const name = allocator_for(b, n, alloc) ?? return;
        return fix(
            b,
            fmt.alloc_print(b.al(), $"pass '{name}'"),
            .{ .begin = n.span.end - 1, .end = n.span.end - 1 },
            name
        );
    }
    if (args.len + 1 == want and params[first] == alloc) {
        const name = allocator_for(b, n, alloc) ?? return;
        return fix(
            b, fmt.alloc_print(b.al(), $"pass '{name}' first"),
            .{ .begin = args[0].span.begin, .end = args[0].span.begin }, fmt.alloc_print(b.al(), $"{name}, ")
        );
    }
    if (args.len != want + 1 or args[0].data != .ident) return;
    const l = any_local(b, args[0].data.ident) ?? return;
    if (l.ty != alloc) return;
    for p in params[first..] { if (p == alloc) return; }
    const end = if (args.len > 1) args[1].span.begin else args[0].span.end;
    fix(b, "drop the allocator (it isn't taken here)", .{ .begin = args[0].span.begin, .end }, "");
}

// 调用 n 少了分配器：看得见的；没有的话看装着接收者的那个结构体里有没有（bank.accounts.put(k, v) 的 bank.a）
fn allocator_for(b: *Body, n: *ast.Node, alloc: *Type) ?[]const u8 {
    if (visible_allocator(b, alloc)) |x| return x;
    const f = if (n.data is .call c) (if (c.callee.data is .field x) x else return null) else return null;
    const held = if (f.base.data is .field x) x else return null;
    const t = path_type(b, held.base) ?? return null;
    if (t.data != .struct_) return null;
    for x in t.data.struct_.fields.items {
        if (x.ty == alloc) return fmt.alloc_print(b.al(), $"{b.x.c.span_text(b.at(held.base.span))}.{x.name}");
    }
    return null;
}

pub fn method_of_any(b: *Body, t: *Type, name: []const u8) bool {
    return method_of(b.x.c.w, t, name) != null or (t.named() ?? return false).generic_fns.contains(name);
}

/// 这里看得见的分配器怎么写：Allocator 类型的局部变量，或者 self 里这样的字段；没有是 null
pub fn visible_allocator(b: *Body, alloc: *Type) ?[]const u8 {
    var p: ?*Body = b;
    while (p) |o| {
        var i = o.names.items.len;
        while (i > 0) {
            i -= 1;
            const l = o.names.items[i].local;
            if (l.hidden) continue;
            if (l.ty == alloc) return l.name;
            const of = if (l.ty.data is .pointer x) x.elem else l.ty;
            if (l.name != "self" or of.data != .struct_) continue;
            for f in of.data.struct_.fields.items {
                if (f.ty == alloc) return fmt.alloc_print(b.al(), $"self.{f.name}");
            }
        }
        p = o.parent;
    }
    return null;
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
            $"'{func.display}' takes compile-time arguments: call it by its name ('{func.decl.name}(…)'), not through a value"
        );
        for x in args { skip_expr(b, x); }
        return error_expr(b, n.span);
    }
    const want = params.len - first;
    var need = want;
    while (need > 0 and need + first - 1 < func.decl.params.len and func.decl.params[need + first - 1].value != null)
        need -= 1;
    if ((args.len > want and !func.variadic) or args.len < need) {
        const range = if (need == want) fmt.alloc_print(b.al(), $"{want}")
            else fmt.alloc_print(b.al(), $"{need} to {want}");
        const more = if (func.variadic) " or more" else "";
        const plural = if (want == 1) "" else "s";
        rep(
            b, "S010", n.span,
            $"'{func.display}' takes {range}{more} argument{plural}, got {args.len}{param_names(b, func.decl.params, first, args.len)}"
        );
        offer_allocator(b, n, func, args, first, want);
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
        out.push(expr(b, a, params[first + i]));
    }
    for i in [first + args.len .. params.len) {
        const d = call_default(b, func, i, i, n.span);
        if (d == null) return error_expr(b, n.span); // 默认值报过错
        out.push(d);
    }
    return ct_only_result(
        b,
        keeps_queries(
            b, mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = func, .args = out.to_owned_slice() } })
        ),
        n.span
    );
}

// 返回只在编译期有的类型（type、含 type 字段的结构体、#fields 的项……）的函数不生成机器码：运行时的代码里调它，
// 这一次调用就在编译期算（同写了 comptime f(…)），算不了报错——不然生成的代码引用一个不存在的函数
fn ct_only_result(b: *Body, e: *hir.Expr, at: ast.Span) *hir.Expr {
    if (!types.comptime_only(e.ty)
            or in_type_fn(b)
            or b.ct_block_depth != 0
            or (b.func != null and hir.compile_time_sig(b.func)))
        return e;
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
    return if (ri < func.defaults.len) func.defaults[ri] else null;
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
        .error_union_type => |e| if (t.data == .error_union) infer(b, e, t.data.error_union.payload, env, vars),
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

// xs.map(…)、it.collect(a)：链从 seq.items(xs)、seq.of(it) 起（start 是哪个）；一串上没有这个方法的不改
fn chain_from(b: *Body, f: *const ast.FieldExpr, start: []const u8) void {
    const name = spelling.seq_method(f.name) ?? return;
    const at = b.at(f.base.span);
    const c = b.x.c;
    if (name != f.name) {
        c.w.fix(fmt.alloc_print(b.al(), $"write '{start}…).{name}'"), &.{
            .{ .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, .text = start },
            .{ .span = .{ .unit = at.unit, .begin = at.end, .end = at.end }, .text = ")" },
            .{ .span = b.at(f.name_span), .text = name }
        });
        return;
    }
    c.w.fix(fmt.alloc_print(b.al(), $"write '{start}…).{name}'"), &.{
        .{ .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, .text = start },
        .{ .span = .{ .unit = at.unit, .begin = at.end, .end = at.end }, .text = ")" }
    });
}

// 切片上的 .iter()：接着写链的从 seq.items(xs) 起，别的去掉就行
fn drop_iter(b: *Body, n: *ast.Node, f: *const ast.FieldExpr) void {
    const c = b.x.c;
    const at = b.at(n.span);
    const text = c.w.prog.units.items[at.unit].text;
    const recv = c.span_text(b.at(f.base.span));
    const new = if (text[at.end..].trim_start().starts_with(".")) fmt.alloc_print(b.al(), $"seq.items({recv})")
        else recv;
    c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
}

// m.entry(k).or_insert(v)（现在在 m.entry(k) 上）：m.get_or_put(a, k, v)
fn entry_to_get_or_put(b: *Body, n: *ast.Node, f: *const ast.FieldExpr, c: ast.Call) void {
    if (f.name != "entry" or c.args.len != 1) return;
    const cx = b.x.c;
    const at = b.at(n.span);
    const text = cx.w.prog.units.items[at.unit].text;
    const rest = text[at.end..];
    const from = if (rest.starts_with(".or_insert(")) ".or_insert(".len else return;
    var depth: i32 = 1;
    var i = from;
    while (i < rest.len and depth != 0) : (i += 1) {
        if (rest[i] in .{ '(', '[', '{' }) depth += 1;
        if (rest[i] in .{ ')', ']', '}' }) depth -= 1;
        if (rest[i] in .{ '"', '\'', ';' }) return; // 文字里可能有括号：不猜
    }
    if (depth != 0) return;
    const alloc = visible_allocator(b, mem_allocator(cx.w) ?? return) ?? return;
    const new = fmt.alloc_print(
        b.al(), $"get_or_put({alloc}, {cx.span_text(b.at(c.args[0].span))}, {rest[from..i - 1]})"
    );
    cx.fix(
        fmt.alloc_print(b.al(), $"write '{new}'"),
        .{ .unit = at.unit, .begin = f.name_span.begin, .end = at.end + i as u32 }, new
    );
}

// 多给了实参：旁边有个名字多一截（_by、_with）、正好收这么多的（xs.sort(|x, y| => …) 是 sort_by），说它
fn taking(b: *Body, m: *Checker, owner: ?*Type, name: []const u8, n: usize) ?[]const u8 {
    for tail in ([_][]const u8{ "_by", "_with" }) {
        const other = fmt.alloc_print(b.al(), $"{name}{tail}");
        const decl: ?*const ast.FnDecl = if (owner) |t| (if (method_of(b.x.c.w, t, other)) |x| x.decl
            else if (t.named()) |nd| nd.generic_fns.get(other) else null)
            else if (m.syms.get(other)) |i| (if (m.symbols.items[i].decl) |d| (if (d.data is .fn_decl f) f else null)
                else null)
            else null;
        if (decl) |d| if (d.params.len == n) return other;
    }
    return null;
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
    if (c.args.len + first > f.params.len) {
        const other = taking(b, &w.mods[unit], owner, f.name, c.args.len + first);
        const more = if (other) |x| fmt.alloc_print(b.al(), $"; the one that takes them is '{x}'") else "";
        rep(b, "S010", n.span, $"'{f.name}' takes {f.params.len - first} arguments, got {c.args.len}{more}");
        if (other) |x| if (c.callee.data is .field callee)
            b.x.c.fix(fmt.alloc_print(b.al(), $"change to '{x}'"), b.at(callee.name_span), x);
        return call_failed(b, n, c);
    }
    for p in f.params[#min(c.args.len + first, f.params.len)..] { // 少写了（没有默认值的）：不等到推不出类型再说
        if (p.value != null) continue;
        const names = param_names(b, f.params, first, c.args.len);
        rep(b, "S010", n.span, $"'{f.name}' takes {f.params.len - first} arguments, got {c.args.len}{names}");
        return call_failed(b, n, c);
    }
    const m = &w.mods[unit];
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
            fixed[i] = .{ .ty = resolve_type(b.ctx(), a) };
            tpl_env.put(b.al(), p.name, fixed[i].!);
            continue;
        }
        if (a.data == .lambda) lams[i] = a;
        // 参数的类型不靠这个实参推断（copy(dest: []$T, src: []const T) 的 src：T 由前面的实参定了）：照它查实参（&.{ 1, 2 }、.{ … }、
        // .red、null 要它落地）；类型里用到还不知道的编译期参数、解析不了时不给（报的错退回去）
        var want: ?*Type = null;
        if (!has_infer(p.ty) and (p.is_comptime or a.data != .lambda)) {
            while (known < i) : (known += 1) {
                if (checked[known]) |e| infer(b, f.params[known].ty, e.ty, tpl_env, vars.items);
            }
            const mark = w.mark();
            const t = resolve_type(tpl, p.ty);
            if (w.errors != mark.errors or is_err(t)) w.rewind(mark) else want = t;
        }
        if (p.is_comptime) {
            fixed[i] = comptime_arg(b, ct_value(b, check(b, a, want)), a.span) ?? return call_failed(b, n, c);
            tpl_env.put(b.al(), p.name, fixed[i].!);
            continue;
        }
        if (want) |t| {
            checked[i] = check(b, a, t);
        } else if (a.data == .anon_init and p.attrs.len == 1 and p.attrs[0].args.len == 1) { // @like(T) sets: $S
            const t = resolve_type(tpl, p.attrs[0].args[0]);
            if (is_err(t)) return call_failed(b, n, c);
            named_ready(w, t);
            if (t.data != .struct_) {
                rep(b, "S002", a.span, $"'@like' needs a struct, found {tname(b, t)}");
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
            args.push(expr(b, c.args[i - first], pt));
        } else {
            args.push(call_default(b, inst, rt, i, n.span) ?? return call_failed(b, n, c)); // 默认值报过错
        }
        rt += 1;
    }
    if (args.items.len == 0) {
        if (constant_inline(b, inst)) |k| {
            index_callee(b, c, inst); // 折成常量：没有调用的 HIR
            return k;
        }
    }
    return ct_only_result(
        b,
        keeps_queries(
            b, mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = inst, .args = args.to_owned_slice() } })
        ),
        n.span
    );
}

// 编译期参数的值（实参或者默认值，已经折过；调了函数的交给解释器算）：整数、bool、字符串，或者由它们组成的常量结构体、数组（按渲染出的键分实例）；
// 不是的报 S019，报过错的给 null
fn comptime_arg(b: *Body, e: *hir.Expr, at: ast.Span) ?hir.Value {
    if (broken(e)) return null;
    return comptime_value(b, e, at) ?? {
        rep(
            b, "S019", at,
            $"a comptime argument must be a compile-time integer, bool, string, or a struct / array built from them"
        );
        return null;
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

// 没有运行时实参的 fn 实例、体走下去就是 return 一个常量（simd.has("sse2") 在 --cpu 的档里）：调用处直接是这个常量，
// #is_constant、编译期就知道条件的 if / switch（包括提前 return 的写法）都认（不然要等 LLVM 内联完才折掉）。
// 实例的体这时查（只查这种小的：几句以内）
fn constant_inline(b: *Body, inst: *hir.Function) ?*hir.Expr {
    if (!inst.inline_always or inst.decl.body == null) return null;
    const fb = inst.decl.body;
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
    const ret = lambda_body_type(b, n, ps) ?? return null;
    if (is_err(ret)) return ret;
    return b.tt().closure(b.tt().function(ps, ret));
}

// lambda 实参的体按参数的类型试查一遍，拿它的类型（推 Fn(T) $R 的 $R）：顺带造的 lambda 不留（造出来的泛型实例留着：实例的缓存记着它）。
// 查得出类型的、语句块的，报的错不留（后面照真的函数类型再查，会再报）；表达式查不出类型是因为体里有错的：错留着，给错误类型——
// 不然只剩一句“推不出类型”，真正的错看不见
fn lambda_body_type(b: *Body, n: *ast.Node, ps: []const *Type) ?*Type {
    const lam = n.data.lambda;
    const body = lam.body ?? return null;
    if (lam.params.len != ps.len) return null;
    const w = b.x.c.w;
    const mark = w.mark();
    const fns = w.functions.items.len;
    if (body.data == .block) { // 语句块：照返回 void 的查一遍，碰到的 return 记下类型；没有带值的 return 就是 void
        const count = b.x.c.lambda_count;
        var got = Returns{};
        b.trial = &got;
        _ = lambda_with(b, n, lam, b.tt().closure(b.tt().function(ps, b.tt().void_t)), null, null);
        b.trial = null;
        b.x.c.lambda_count = count;
        drop_trial(b, mark, fns);
        const t = got.first ?? return if (got.null_) null else b.tt().void_t;
        return if (got.null_ and t.data != .optional and t.data != .void_) b.tt().optional(t) else t;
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

// 按绑定造（或者找到已经造过的）泛型函数的实例；在模板所在的模块 m 里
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
        const pt = p.ty ?? continue;
        if (pt.data != .fn_type or !pt.data.fn_type.closure or pt.data.fn_type.ret == null) continue;
        const ft = pt.data.fn_type;
        var rv: RawList([]const u8) = .{};
        infer_vars(ft.ret, &rv, a);
        var known = true;
        for v in rv.items { known = known and env.contains(v); }
        if (known) { rv.deinit(a); continue; };
        const mark = m.w.mark();
        var ps = List(*Type).init(a);
        var ok = true;
        for q in ft.params {
            const qt = resolve_type(tpl, q);
            ok = ok and !is_err(qt);
            ps.push(qt);
        }
        ok = ok and m.w.errors == mark.errors;
        m.w.rewind(mark);
        if (!ok) { ps.deinit(); rv.deinit(a); continue; };
        const body_t = lambda_body_type(b, ln, ps.items);
        ps.deinit();
        rv.deinit(a);
        const rt = body_t ?? continue;
        if (is_err(rt)) return null; // 体里的错报过了
        infer(b, ft.ret, rt, env, vars.items);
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
            for p, i in f.params, [0..) {
                var mine: RawList([]const u8) = .{};
                defer mine.deinit(a);
                infer_vars(p.ty, &mine, a);
                if (!mine.items.contains(v)) continue;
                who = p.name;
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
            rep(b, "S026", at, $"can't infer the type of '{who}': give the literal a type, e.g. '3 as i32'");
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
        return lambda_untyped(b, n, lam);
    }
    const want = s.data.function;
    const in_query = top_body(b).lambda_params.contains(n); // 查询里收全部范围变量的 lambda：没全用上不报
    if (lam.params.len != want.params.len) {
        const plural = if (lam.params.len == 1) "" else "s";
        rep(
            b, "S010", n.span,
            $"this lambda takes {lam.params.len} parameter{plural}, but here it must take {want.params.len}"
        );
        return error_expr(b, n.span);
    }
    const c_ptr = expected.data != .closure;
    const c = b.x.c;
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl);
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer_fn.display}.l{id}"), .name_span = n.span, .body = lam.body };
    const func = mem.create(b.al(), hir.Function);
    func.* = .{
        .decl,
        .display = decl.name,
        .symbol = fmt.alloc_print(b.al(), $"{outer_fn.symbol}.l{id}"),
        .unit = c.unit,
        .home = outer_fn.home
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
    } else if (want.ret.data == .void_) {
        if (stmt(&inner, body_node)) |x| blk.stmts.push(b.al(), x); // |x| io.print(…)：当语句
    } else {
        blk.stmts.push(b.al(), make_return(&inner, body_node.span, expr(&inner, body_node, want.ret)));
    }
    func.body = blk;
    finish_body(&inner, func, n.span, errors);
    func.captured = mem.dupe(b.al(), *hir.Local, frame.captured.items); // 调试信息：抓到的变量按原名看（生成时 debug.captured_vars）
    func.captured_by_value = frame.boxed;
    func.nullable_context = !c_ptr and frame.captured.items.len == 0;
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
fn any_local(b: *Body, name: []const u8) ?*hir.Local {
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
    const tt = b.tt();
    const sig = f.ty.!.data.function;
    const fn_ = mem.create(b.al(), hir.Function);
    fn_.* = .{
        .decl = f.decl,
        .display = f.display,
        .symbol = fmt.alloc_print(b.al(), $"{f.symbol}.fn"),
        .unit = c.unit,
        .home = f.home,
        .udas = f.udas,
        .thunk_of = f
    }; // 属性跟着（#attr(f, T)）；跟着原函数生成
    var params = List(*hir.Local).init(b.al());
    var ps = List(*Type).init(b.al());
    defer ps.deinit();
    const span = f.decl.name_span;
    const ctx = mem.create(b.al(), hir.Local);
    ctx.* = .{
        .name = "__ctx",
        .ty = tt.pointer(tt.u8_t(), true, false, false),
        .span = .{ .unit = f.unit, .begin = span.begin, .end = span.end },
        .is_param = true,
        .hidden = true
    };
    params.push(ctx);
    ps.push(ctx.ty);
    var args = List(*hir.Expr).init(b.al());
    for pt, i in sig.params, [0..) {
        const l = mem.create(b.al(), hir.Local);
        l.* = .{
            .name = fmt.alloc_print(b.al(), $"a{i}"),
            .ty = pt,
            .span = ctx.span,
            .is_param = true,
            .hidden = true,
            .param_index = ps.items.len as u32
        };
        params.push(l);
        ps.push(pt);
        args.push(mk_at(b, pt, ctx.span, .{ .local = l }));
    }
    fn_.ty = tt.function(ps.items, sig.ret);
    fn_.nullable_context = true;
    fn_.params = params.to_owned_slice();
    const call_e = mk_at(b, sig.ret, ctx.span, .{ .call = .{ .callee = f, .args = args.to_owned_slice() } });
    const blk = mem.create(b.al(), hir.Block);
    blk.* = .{ .span = ctx.span };
    const s = mem.create(b.al(), hir.Stmt);
    s.* = .{
        .span = ctx.span,
        .data = if (sig.ret.data == .void_) .{ .expr = call_e } else .{ .return_ = .{ .value = call_e } }
    };
    blk.stmts.push(b.al(), s);
    fn_.body = blk;
    c.w.functions.push(c.w.a, fn_);
    c.thunks.put(b.al(), f, fn_);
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
        b.x.c.err(
            "S011", callee.span,
            fmt.alloc_print(b.al(), $"this is {tname(b, callee.ty)}, not a function, so it can't be called")
        );
        return error_expr(b, n.span);
    }
    const want = s.data.function;
    if (args.len != want.params.len) {
        const plural = if (want.params.len == 1) "" else "s";
        rep(b, "S010", n.span, $"this {tname(b, callee.ty)} takes {want.params.len} argument{plural}, got {args.len}");
        return error_expr(b, n.span);
    }
    var out = List(*hir.Expr).init(b.al());
    for a, i in args, [0..) { out.push(expr(b, a, if (want.params[i] == tt.per_paste()) null else want.params[i])); }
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
pub fn paste_call(
    b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call, pre: []const ?*hir.Expr
) *hir.Expr {
    const f = func.decl;
    b.x.c.w.borrow(f);
    index_callee(b, c, func); // 贴进来的没有调用的 HIR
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
            $"'{func.display}' takes {f.params.len - self_n} arguments, got {total - self_n}{param_names(b, func.decl.params, self_n, total - self_n)}{empty}"
        );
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
            const outer_arg = b.interp_arg;
            b.interp_arg = if (a.data == .if_expr or a.data == .switch_expr) a else null;
            const v0 = check(b, a, null);
            b.interp_arg = outer_arg;
            var v = v0;
            if (v.ty.data == .pointer and !v.ty.data.pointer.many and v.ty.data.pointer.elem.data == .array)
                v = coerce(b, v, tt.slice(v.ty.data.pointer.elem.data.array.elem, true)); // &buf
            if (is_err(v.ty)) return error_expr(b, n.span);
            if (is_interp(v.ty)) { // fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
                pf.interps.push(b.al(), .{ .name = p.name });
                continue;
            }
            if (!types.is_string(v.ty)) {
                // io.println(n)：数、bool、枚举放进 $"…" 就是文本，带改法
                const plain = v.ty.is_numeric() or v.ty.data == .bool_ or v.ty.data == .enum_;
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
                    b.x.c.guess(
                        "write 'try' in front",
                        .{ .unit = at.unit, .begin = at.begin, .end = at.begin },
                        "try "
                    );
                } else {
                    rep(b, "S002", a.span, $"this takes a string or an interpolated string, found {tname(b, v.ty)}");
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

// first 以后报在 fn 的声明里的改报在调用处，说法前面说明是贴的时候出的
fn retarget(b: *Body, first: usize, func: *hir.Function, at: ast.Span) void {
    const fb = func.decl.body ?? return;
    const w = b.x.c.w;
    const to = b.at(at);
    for *d in w.diags.items[first..] {
        if (d.span.unit != func.unit or d.span.begin < func.decl.name_span.begin or d.span.end > fb.span.end) continue;
        d.span = to;
        d.message = fmt.alloc_print(w.a, $"'{func.display}' can't be pasted here: {d.message}");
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
            blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, r, n.span), .rhs = x } }));
        }
    }
    blk.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = pf.exit } }));
    return st(b, n.span, .{ .block = blk });
}
