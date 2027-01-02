//*
泛型函数的调用：从实参推出 $T、编译期的参数，lambda 的结果推 $R，按参数找到（或者造出）那个实例。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .dangling;
import .hir;
import .guesses;
import .padding;
import .regions;
import .types;
import .code_index;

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
// owner 是泛型方法所在的类型，self_arg 是 x.f() 的 x；through：f 是接口带默认实现的方法
pub fn generic_call(
    b: *Body, n: *ast.Node, f: *ast.FnDecl, unit: u32, owner: ?*Type, c: ast.Call, self_arg: ?*hir.Expr,
    through: ?ByIface = null
) *hir.Expr {
    const w = b.x.c.w;
    deprecated_use(b.x.c, deprecated_in(f.attrs), f.name, b.at(c.callee.span), unit);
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
    const result_want = if (b.call_want.call == n) b.call_want.ty else null; // 查实参以前拿：里面的调用会盖掉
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
    if (through) |x| if (x.it.env) |e| tpl_env.add(b.al(), e);
    const tpl = in_iface(Ctx{ .c = m, .owner, .env = tpl_env }, through);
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
    const words_were = b.words_of;
    defer b.words_of = words_were;
    for a, k in c.args, [0..) {
        const i = k + first;
        const p = f.params[i];
        if (is_type_kw(p.ty)) {
            const errors = w.errors;
            fixed[i] = .{ .ty = resolve_type(b.ctx(), a) };
            if (w.errors != errors) type_first(b, f, i, m.unit);
            tpl_env.put(b.al(), p.name, fixed[i].!);
            if (fixed[i].!.ty.data == .struct_) b.words_of = fixed[i].!.ty; // 后面实参里只是名字的 .x 多半说的是它的字段
            continue;
        }
        if (a.data == .lambda) lams[i] = a;
        // parallel_map(pool, a, xs, .{}, |x| => …)：选项和函数写反了，要函数的地方是 .{}
        if (wanted_params(f.params[i].ty) != null and a.data in .{ .anon_init, .typed_init }) {
            var names: []const u8 = "";
            for x in f.params { names = fmt.alloc_print(b.al(), $"{names}{if (names.len == 0) "" else ", "}{x.name}"); }
            rep(
                b, "S002", a.span,
                $"'{f.name}' takes a function for '{f.params[i].name}', found '{n_text(b, a.span)}': its parameters are ({names})"
            );
            return call_failed(b, n, c);
        }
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
            if (a.data == .string_lit) index_field_text(b, a);
            for at in p.attrs { // comptime @checked(f) s: S：值总是知道的
                if (at.name == "checked" and !is_err(v.ty))
                    if (checks_with(tpl, at, v.ty)) |says| check_known(b, says, v, a);
            }
            fixed[i] = comptime_arg(b, ct_value(b, v), a.span) ?? return call_failed(b, n, c);
            tpl_env.put(b.al(), p.name, fixed[i].!);
            continue;
        }
        if (want) |t| {
            if (is_interp(t)) continue; // $"…" 交给 fmt.Interp：不是值，贴进去时再看它的洞（同不是泛型的）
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
    const inst = fn_instance(
        b, m, f, owner, fixed, checked, lams, n.span, through, result_want
    ) ?? return call_failed(b, n, c);
    const sig = inst.ty ?? return call_failed(b, n, c);
    if (sig.data.function.ret.data == .meta) {
        index_instance_call(b, c, inst); // 类型函数的调用（Item([]const u32)）：结果是类型、没有调用的 HIR，名字在这里登记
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
            const v = coerce(b, checked[i].!, pt);
            args.push(v);
            if (i >= first and !is_err(v.ty))
                if (param_at(inst, i)) |l| if (l.checked) |says| check_known(b, says, v, c.args[i - first]);
        } else if (i >= first and i - first < c.args.len) {
            args.push(argument(b, c.args[i - first], pt, inst, i, i - first + 1 == c.args.len));
        } else {
            args.push(call_default(b, inst, rt, i, n.span) ?? return call_failed(b, n, c)); // 默认值报过错
        }
        rt += 1;
    }
    if (inst.runs_later) loop_captures(b, n, inst, args.items, c.args);
    dangling.after_call(b, inst, args.items, n.span);
    regions.shared_between_threads(b, inst, args.items, n.span);
    regions.note_given(b, inst, args.items);
    if (args.items.len == 0) {
        if (constant_inline(b, inst)) |k| {
            index_instance_call(b, c, inst); // 折成常量：没有调用的 HIR
            return k;
        }
    }
    const made = mk(b, sig.data.function.ret, n.span, .{ .call = .{
        .callee = inst,
        .args = given_away(b, inst, args.to_owned_slice())
    } });
    if (f.name == "as_bytes") padding.check_call(b, made);
    return ct_only_result(b, keeps_queries(b, made), n.span);
}

// 编译期参数的值（实参或者默认值，已经折过；调了函数的交给解释器算）：整数、bool、字符串，或者由它们组成的常量结构体、数组（按渲染出的键分实例）；
// 不是的报 S019，报过错的给 null
pub fn comptime_arg(b: *Body, e: *hir.Expr, at: ast.Span) ?hir.Value {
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
            $"a comptime argument must be a compile-time integer, bool, string, or a struct / array built from them{by_cases(b, e, at)}"
        );
        return null;
    };
}

// 枚举、bool 的值运行时才知道，参数要编译期知道：每种各调一次。字节序的说 mem.read_ordered（2027-01-01：TIFF 头上写着大端小端）
fn by_cases(b: *Body, e: *const hir.Expr, at: ast.Span) []const u8 {
    const a = b.al();
    const said = b.x.c.span_text(b.at(at));
    if (said.len == 0 or said.len > 40) return "";
    if (e.ty.data == .bool_) return fmt.alloc_print(
        a,
        $"; '{said}' is only known when the program runs, so call it once for each case: 'if ({said}) f(…, true) else f(…, false)'"
    );
    const et = if (e.ty.data is .enum_ x) x else return "";
    const names = et.members.items;
    if (names.len < 2 or names.len > 4) return "";
    if (et.named.display == "Endian") return fmt.alloc_print(
        a,
        $"; '{said}' is only known when the program runs: 'mem.read_ordered(T, bytes, {said})' reads in either byte order"
    );
    var cases = List(u8).init(a);
    for m in names { cases.print($"{if (cases.items.len == 0) "" else ", "}.{m.name} => f(…, .{m.name})"); }
    return fmt.alloc_print(
        a,
        $"; '{said}' is only known when the program runs, so call it once for each case: 'switch ({said}) {{ {cases.items} }}'"
    );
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

pub fn top_body(b: *Body) *Body {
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
pub fn own_lambda_type(b: *Body, n: *ast.Node, lam: ast.Lambda) ?*Type {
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

// lambda 的结果（gives 里写的类型参数）从体里看不出时，按函数的结果 ret 落到 want 上推
fn infer_lambda_gives(b: *Body, gives: ?*ast.Node, ret: ?*ast.Node, want: *Type, env: *Env) void {
    var names: RawList([]const u8) = .{};
    defer names.deinit(b.al());
    infer_vars(gives, &names, b.al());
    const r = ret ?? return;
    const lands = if (r.data != .error_union_type and want.data is .error_union e) e.payload else want;
    if (lands.data != .void_) infer(b, r, lands, env, names.items);
}

// 参数 Fn(T) $R 的结果里还没推出来的几个名字（$R）：别的实参定了的不算
fn still_open(b: *Body, param: ?*ast.Node, env: *const Env) []const []const u8 {
    const pt = param ?? return &.{};
    const fp = if (pt.data is .ptr_type x) x.elem else pt;
    if (fp.data != .fn_type) return &.{};
    var names: RawList([]const u8) = .{};
    infer_vars(fp.data.fn_type.ret, &names, b.al());
    var k: usize = 0;
    while (k < names.items.len) { if (env.contains(names.items[k])) _ = names.remove(k) else k += 1; }
    return names.items;
}

// 照 lambda 的体推出来的结果落不到外面要的类型上时，换成外面要的再试查一遍体，查得过就用它（2026-12-31）：
// .items = c.map(&xs, |x| => .{ .value = x, … }) 要 []const Item，体自己看是没名字的结构体；.values = c.map(ms, |m| => m.total)
// 要 []const ?f64，体是 f64。原来就落得上的一概不动：外面要 i64、体给 i32 的照旧在 i32 里算完再转
fn follow_want(
    b: *Body, tpl: Ctx, n: *ast.Node, ft: ast.FnType, ret: ?*ast.Node, want0: *Type, env: *Env,
    open: []const []const u8
) void {
    const r = ret ?? return;
    const lam = n.data.lambda;
    if (open.len == 0 or lam.body == null or lam.params.len != ft.params.len) return;
    const want = if (r.data != .error_union_type and want0.data is .error_union e) e.payload else want0;
    const w = b.x.c.w;
    const mark = w.mark();
    const now = resolve_type(tpl, r);
    if (is_err(now) or w.errors != mark.errors) return w.rewind(mark);
    if (now == want or lands_on(b, now, want, n.span)) return;
    const next = mem.create(b.al(), Env);
    next.* = .{};
    for kv in env.items { if (!open.contains(kv.key)) next.put(b.al(), kv.key, kv.value); }
    infer(b, r, want, next, open);
    for v in open { if (!next.contains(v)) return; }
    const then = Ctx{ .c = tpl.c, .owner = tpl.owner, .env = next, .self_t = tpl.self_t, .iface = tpl.iface };
    const ps = mem.alloc(b.al(), *Type, ft.params.len);
    for *to, q in ps, ft.params { to.* = resolve_type(then, q); }
    const gives = resolve_type(then, ft.ret);
    if (w.errors != mark.errors) return w.rewind(mark);
    const fns = w.functions.items.len;
    const count = b.x.c.lambda_count;
    _ = lambda_with(b, n, lam, b.tt().closure(b.tt().function(ps, gives)), null, null);
    b.x.c.lambda_count = count;
    const fits = w.errors == mark.errors;
    drop_trial(b, mark, fns, n.span);
    if (fits) for v in open { env.put(b.al(), v, next.get(v).!); };
}

// 一个 from 类型的值能不能直接放进 to
fn lands_on(b: *Body, from: *Type, to: *Type, at: ast.Span) bool {
    const w = b.x.c.w;
    const mark = w.mark();
    const e = coerce(b, local_ref(b, hidden_local(b, "__lands", from, at), at), to);
    const ok = w.errors == mark.errors and !is_err(e.ty);
    w.rewind(mark);
    return ok;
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
    if (body.data == .block or picks(body, .block)) { // 语句块：照返回 void 的查一遍，碰到的 return 记下类型；没有带值的 return 就是 void
        const count = b.x.c.lambda_count;
        var got = Returns{};
        b.trial = &got;
        _ = lambda_with(b, n, lam, b.tt().closure(b.tt().function(ps, b.tt().void_t)), null, null);
        b.trial = null;
        b.x.c.lambda_count = count;
        if (got.first == null and got.null_ and w.errors != mark.errors) { // return null 和一个有错的 return：说那个错
            drop_functions(b, fns, n.span);
            return b.tt().error_t;
        }
        drop_trial(b, mark, fns, n.span);
        if (never) |p| p.* = got.first == null and got.fails and got.ends;
        var t = got.first ?? if (got.null_ or got.loose) return null else b.tt().void_t;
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
    if (is_err(v.ty) and w.errors != 0) { // 体里的，或者早先别处报过、连带到这里的：不再说一句“推不出类型”
        drop_functions(b, fns, n.span);
        return v.ty;
    }
    drop_trial(b, mark, fns, n.span);
    if (is_err(v.ty) or v.ty.is_untyped()) return null;
    return v.ty;
}

// 试查时报的错、造的 lambda 都不要
fn drop_trial(b: *Body, mark: World.Mark, fns: usize, trial: ast.Span) void {
    b.x.c.w.rewind(mark);
    drop_functions(b, fns, trial);
}

// x 是不是 of 里的 lambda（隔着几层也算）。查询翻出来的 lambda 位置是合成的，看位置认不出来（2026-12-31：ORM 的测试编出没有体的函数）
fn made_in(x: *const hir.Function, of: *const hir.Function) bool {
    var f = x.lambda_of;
    while (f) |p| : (f = p.lambda_of) { if (p == of) return true; }
    return false;
}

// 第 fns 个以后、写在 trial（那个 lambda）里面的不留。外面的留着：这个函数里别处声明的局部类型，它的方法恰好这时才定下签名，
// 丢了就没有机器码（2026-12-31：依赖包里 c.state_from(.{}, |a, _| => { var s = State{}; … }) 的 State.deinit）
fn drop_functions(b: *Body, fns: usize, trial: ast.Span) void {
    const w = b.x.c.w;
    if (b.func) |of| {
        const pre = fmt.alloc_print(b.al(), $"{of.symbol}.");
        var k = fns;
        for x in w.functions.items[fns..] {
            const at = x.decl.name_span;
            if (made_in(x, of) or x.symbol.starts_with(pre) and at.begin >= trial.begin and at.end <= trial.end)
                continue;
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

// lambda 的参数个数和 f 要的对不上：同一处名字开头一样、正好收 got 个的那个（map 旁边的 map_at）。没有是空的
fn namesake(b: *Body, m: *Checker, f: *ast.FnDecl, owner: ?*Type, got: usize) []const u8 {
    const fits = |x: *ast.FnDecl| => x != f
        and x.name.starts_with(f.name)
        and x.params.any(|p| => (wanted_params(p.ty) ?? got + 1) == got);
    var found: []const u8 = "";
    if (owner) |t| if (t.named()) |nd| {
        var it = nd.generic_fns.iter();
        while (it.next()) |e| { if (fits(e.value) and (found.len == 0 or e.key.len < found.len)) found = e.key; }
    };
    if (owner == null) for s in m.symbols.items {
        const d = s.decl ?? continue;
        if (s.kind == .fn_ and d.data is .fn_decl x)
            if (fits(x) and (found.len == 0 or s.name.len < found.len)) found = s.name;
    }
    return if (found.len == 0) "" else fmt.alloc_print(b.al(), $"; '{found}' calls it with {got}");
}

// 按绑定造（或者找到已经造过的）泛型函数的实例；在模板所在的模块 m 里
fn untyped_param(l: ast.Lambda) ?*const ast.LambdaParam {
    for *p in l.params { if (p.ty == null) return p; }
    return null;
}

/// 经哪个接口调的、里面的 Self 是谁：接口带默认实现的泛型方法（w.write_value(x, .little)）按它们造实例
pub const ByIface = struct { it: *types.InterfaceInfo, t: *Type };

pub fn in_iface(x: Ctx, through: ?ByIface) Ctx {
    const h = through ?? return x;
    var out = x;
    out.self_t = h.t;
    out.iface = h.it;
    return out;
}

pub fn fn_instance(
    b: *Body, m: *Checker, f: *ast.FnDecl, owner: ?*Type, fixed: []?hir.Value, checked: []?*hir.Expr,
    lams: []?*ast.Node, at: ast.Span, through: ?ByIface = null, result_want: ?*Type = null
) ?*hir.Function {
    const a = b.al();
    const env = mem.create(a, hir.Env);
    env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            env.add(a, te);
        }
    }
    if (through) |x| if (x.it.env) |e| env.add(a, e);
    const scratch = mem.c_allocator(); // 用完就放：放在区里的话，分析完才还
    var vars: RawList([]const u8) = .{};
    defer vars.deinit(scratch);
    for p in f.params { infer_vars(p.ty, &vars, scratch); }
    const tpl = in_iface(Ctx{ .c = m, .owner, .env }, through);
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
        const open = still_open(b, p.ty, env);
        if (!infer_result(b, tpl, p.ty, ln, env, vars.items)) return null;
        // main() !u8 里的 return io.run(|fs| => { …; return 0; })：0 没有类型，照这次调用的结果要什么推
        if (result_want) |t| if (ln.data == .lambda) if (p.ty) |pt| {
            const fp = if (pt.data is .ptr_type x) x.elem else pt;
            if (fp.data is .fn_type ft) {
                infer_lambda_gives(b, ft.ret, f.ret, t, env);
                follow_want(b, tpl, ln, ft, f.ret, t, env, open);
            }
        };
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
            code_index.index_impl_use(b.x.c, b.at(at), st, it_t);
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
                            $"this lambda takes {got} parameter{if (got == 1) "" else "s"}, but '{f.name}' calls it with {n}: '{m.span_text(m.at(p.ty.!.span))}'{namesake(b, m, f, owner, got)}"
                        );
                        return null;
                    };
                if (lams[i]) |l| { // co.generator(u32, .{}, |y, n: u32| => …)：y 的类型没处来
                    if (l.data == .lambda and only_result(p.ty, v, env, a)) { // 参数的类型都知道了：看不出的是它给什么
                        rep(
                            b, "S026", l.span,
                            $"nothing says what this lambda gives '{f.name}': all it gives is null, errors or literals, so write the type on one of them: '0 as u8', 'null as ?T' (an error handed on as a value: 'e as ?anyerror')"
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
    const op: u64 = if (owner != null) #int_from_ptr(owner) else if (through) |x| #int_from_ptr(x.t) else 0;
    const looked = fmt.alloc_print(ta, $"{fp}/{op}{key_text}");
    if (m.fn_instances.get(looked)) |fn_| {
        if (b.ct_error_mark == null) fn_.moot = false; // 别处正经用着
        return fn_;
    }
    // 每一层都拿上一层里新写的类型再造自己（const Both = struct { a: T, b: T }; f(Both)）：同类型的实例，太深就停
    var deep: u32 = 0;
    for k in key_args.items { if (k == .ty) deep = #max(deep, types.instance_depth(k.ty)); }
    if (keeps_growing(b.x.c, f.name, deep, 0, b.at(at))) return null;
    const key = mem.dupe(a, u8, looked);
    const func = new_function(tpl, f, owner, true);
    if (through) |x| is_default(a, func, x.it, x.t);
    if (key_args.items.len != 0) {
        func.symbol = fmt.alloc_print(a, $"{func.symbol}{key_text}");
        func.display = fmt.alloc_print(a, $"{func.display}{args_text(ta, key_args.items, false)}");
    }
    func.site = b.used_at(at);
    func.made_in = b.func;
    func.moot = b.ct_error_mark != null;
    func.bounds = bounds.to_owned_slice();
    m.fn_instances.put(a, key, func);
    func.inst_key = key;
    func.inst_mod = m.unit;
    const first_diag = m.w.diags.items.len;
    // 编译期参数不在签名里（comptime key: Field(T)）：类型在这里算一遍，写错了要报——查实参时是试着算的，报的错退掉了
    for p in f.params { if (p.is_comptime and !has_infer(p.ty)) _ = resolve_type(tpl, p.ty); }
    resolve_signature(m.w, func);
    if (is_moot(func)) m.w.drop_since(first_diag, null);
    if (m.w.diags.items.len > first_diag) { // 签名里的错也指到调用处
        m.w.note_since(first_diag, func.site, fmt.alloc_print(a, $"in the instance '{func.display}' made here"));
        note_made_chain(m.w, first_diag, func);
    }
    return func;
}
