//*
表达式（同 C++ 的 check/exprs.cpp、operators.cpp、types.cpp）：字面量、名字、运算和常量的折叠、as、字段和下标、切片、
结构体 / 联合 / 数组的字面量、可选和错误、落地（coerce）和两边统一（unify）。
*//

import .code_index.{index_expr, index_member, index_builtin, index_callee, probing, probe_names, probe_module, probe_type, probe_errors, builtin_detail};
import std.core.mem;
import std.core.fmt;
import std.core.math;
import std.core.collections.{List};
import ..syntax.ast;
import ..syntax.lexer.{Tok, tok_text};
import .hir;
import .types;
pub import .types.{fits};

// ---------------------------------------------------------------- 表达式

// 查一个表达式并落到 expected 上；整个交出去的局部变量记一下（S106 不管它了）
pub fn expr(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const e = check(b, n, expected);
    if (e.data == .local) {
        e.data.local.released = true;
        e.data.local.copied = true;
    }
    return coerce(b, e, expected);
}

pub fn check(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const e = check_node(b, n, expected);
    const c = b.x.c;
    if (c.w.opts.index != null) index_expr(b, n, e); // LSP 的索引：类型、名字 → 声明
    // LSP：出错的调用常是被调的或者一个实参不对就返回了、后面的没查（占位的实例、试查里最常见）：被调的名字记进索引、
    // 实参试查一遍。套着出错的调用每层都再查一遍，限三层，免得指数地多（同 C++ 版）
    if ((c.w.opts.index != null or c.w.opts.probe != null) and is_err(e.ty) and n.data == .call and c.fallback_depth < 3) {
        c.fallback_depth += 1;
        index_callee(b, n.data.call.callee);
        for arg in n.data.call.args { shadow_expr(b, arg); }
        c.fallback_depth -= 1;
    }
    return e;
}

// LSP：成员（字段、枚举成员、联合变体）用到的地方 → 声明。shorthand：简写的 .x，同时是同名局部变量的用处
pub fn member_use(b: *Body, name_span: ast.Span, t: *Type, name: []const u8, short: bool) void {
    if (b.x.c.w.opts.index != null) index_member(b.x.c, b.at(name_span), t, name, short);
}

fn check_node(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    switch (n.data) {
        .field, .index, .slice, .deref, .unwrap, .unwrap_error, .call => {
            if (pending_opt_link(b, n)) |link| return opt_chain(b, n, link);
        },
        else => {},
    }
    switch (n.data) {
        .int_lit => |text| return int_lit(b, n, text),
        .float_lit => |text| return float_lit(b, n, text, expected),
        .comptime_expr => |value| { // comptime e：检查时就算，结果是常量
            const e = check(b, value, expected);
            if (is_err(e.ty) or e.ty.is_untyped() or is_constant(e)) return e;
            return ct_eval(b, e, b.at(n.span), false) ?? error_expr(b, n.span);
        },
        .slice => |se| return slice_expr(b, n, se),
        .deref => |base| {
            const ptr = check(b, base, null);
            if (is_err(ptr.ty)) return error_expr(b, n.span);
            if (ptr.ty.data != .pointer or ptr.ty.data.pointer.many) {
                rep(b, "S002", n.span, $"'.*' needs a single-item pointer, found {tname(b, ptr.ty)}");
                return error_expr(b, n.span);
            }
            return mk(b, ptr.ty.data.pointer.elem, n.span, .{ .deref = ptr });
        },
        .char_lit => |ch| return mk(b, tt.untyped_int_t, n.span, .{ .int = ch as i512 }),
        .string_lit => |s| return mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = s }),
        .istring => |parts| { // 洞都是编译期就知道的：就是一个字符串常量（有运行时的洞的不当值：不偷偷分配，syntax.md 第 15 节）
            const v = ct_istring(b, parts, "an interpolated string used as a value (to build one at run time, write 'fmt.alloc_print(a, $\"…\")' or 'fmt.buf_print(&buf, $\"…\")')") ?? return error_expr(b, n.span);
            return mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = v });
        },
        .bool_lit => |v| return mk(b, tt.bool_t, n.span, .{ .bool_ = v }),
        .null_lit => {
            if (expected != null) {
                if (expected.data == .union_ and expected.data.union_.choice) {
                    if (expected.data.union_.variant_index("null")) |i| return mk(b, expected, n.span, .{ .union_init = .{ .variant = i as u32, .payload = null } });
                    rep(b, "S002", n.span, $"'{tname(b, expected)}' does not include null");
                    return error_expr(b, n.span);
                }
                if (expected.data == .optional) return mk(b, expected, n.span, .opt_none);
                if (is_err(expected)) return error_expr(b, n.span);
                if (expected.data == .anyval) return mk(b, b.tt().optional(b.tt().anyval_t), n.span, .opt_none); // #StructField 的 .default：落到 .type 上时再定
                if (expected.data == .error_union and expected.data.error_union.payload.data == .optional) { // E!?T：没错、是 null
                    return mk(b, expected, n.span, .{ .err_wrap_ok = mk(b, expected.data.error_union.payload, n.span, .opt_none) });
                }
                rep(b, "S002", n.span, $"'null' needs an optional type ('?T'), but {tname(b, expected)} is expected");
            } else {
                rep(b, "S006", n.span, $"'null' needs a type to land on: give the variable an optional type ('?T')");
            }
            return error_expr(b, n.span);
        },
        .undefined_lit => {
            if (expected != null) {
                if (!is_err(expected) and !expected.is_untyped()) return mk(b, expected, n.span, .undef);
            }
            rep(b, "S002", n.span, $"'undefined' needs a type to land on: a variable's initial value, a field, or an argument");
            return error_expr(b, n.span);
        },
        .ident => |name| return ident(b, n, name, expected),
        .binary => |bin| return binary(b, n, bin, expected),
        .unary => |u| return unary(b, n, u, expected),
        .as_expr => |a| return as_expr(b, n, a),
        .call => |c| return call(b, n, c, expected),
        .field => |f| return field(b, n, f, expected),
        .index => |ix| return index(b, n, ix),
        .enum_lit => |name| return enum_lit(b, n, name, expected),
        .unwrap => |base| return unwrap(b, n, base),
        .unwrap_error => |base| return unwrap_error(b, n, base),
        .catch_expr => |c| return catch_expr(b, n, c, expected),
        .try_expr => |v| return try_expr(b, n, v, expected),
        .error_lit => |name| return error_lit(b, n, name, expected),
        .return_expr, .throw_expr, .break_expr, .continue_expr, .unreachable_lit => return diverging(b, n),
        .block => |blk| return branch_exit(b, n, blk),
        .anon_init => |items| return anon_init(b, n, items, expected),
        .lambda => |lam| return lambda(b, n, lam, expected),
        .builtin_call => |bc| return builtin_call(b, n, bc, expected),
        .switch_expr => |sw| return switch_value(b, n, sw, expected),
        .typed_init => |ti| return typed_init(b, n, ti),
        .if_expr => |i| return if_value(b, n, i, expected),
        .unsupported => |what| {
            b.x.c.unsupported(b.at(n.span), what);
            return error_expr(b, n.span);
        },
        .error_node => return error_expr(b, n.span),
        .await_expr => |v| return await_expr(b, n, v),
        .in_expr => |ie| return in_expr(b, n, ie),
        .query => |q| return query_value(b, n, q),
        .yield_expr => { // 当表达式用：跑这条语句（恢复以后接着往下），值是 void
            const blk = new_block(b, n.span);
            if (stmt(b, n)) |x| blk.stmts.push(b.al(), x).!;
            return stmt_expr(b, tt.void_t, n.span, blk, mk(b, tt.void_t, n.span, .undef));
        },
        .self_type, .ptr_type, .slice_type, .array_type, .optional_type, .error_enum_type, .error_set_type, .error_union_type, .fn_type => return type_value(b, resolve_type(b.ctx(), n), n.span), // ?f.type、[]T：类型当值（只在编译期有）
        .container_type, .distinct_type, .interface_type => { // 类型函数里造的类型（return struct { … };）：名字是实例的名字（同 #Struct）
            const f = b.func;
            if (f == null) {
                // 模块级 if 选类型时没有函数上下文。只返回错误占位类型会让布局计算把它当成零字节。
                rep(b, "S005", n.span, $"declare the type before using it in an expression: 'const Name = struct {{ … }};'");
                return error_expr(b, n.span);
            }
            if (!in_type_fn(b)) {
                rep(b, "S005", n.span, $"a type written in a function is declared: 'const Name = struct {{ … }};' (or returned from a type function)");
                return error_expr(b, n.span);
            }
            return type_value(b, local_type(b.ctx(), n, f.display, f.symbol, n.span), n.span);
        },
        .range, .switch_range => {
            rep(b, "S002", n.span, $"a range 'a..b' goes in a 'for', a slice ('xs[a..b]') or a switch prong, not where a value is expected");
            return error_expr(b, n.span);
        },
        .while_loop, .for_loop => {
            rep(b, "S002", n.span, $"a loop isn't a value; use a variable or return the result from a function");
            return error_expr(b, n.span);
        },
        .infer_type => {
            rep(b, "S005", n.span, $"'$T' names a type to infer: it only goes in a parameter's type");
            return error_expr(b, n.span);
        },
        else => { // 语句、声明（解析器只在语句的位置上给）
            rep(b, "S002", n.span, $"a {#tag_name(n.data)} isn't a value");
            return error_expr(b, n.span);
        },
    }
}

// 整数字面量：原样（带 _ 和 0x / 0o / 0b）；最多 511 位
// 浮点字面量：精确的有理数（十进制、十六进制的 0x1.8p3 都是，math.RatBig.parse；数的类型 ②，同 Go 的无类型常量）；
// 要的是浮点类型时当场舍入一次落地，不然是没定类型的常量
fn float_lit(b: *Body, n: *ast.Node, text: []const u8, expected: ?*Type) *hir.Expr {
    const r = math.RatBig.parse(&b.x.c.w.consts, text);
    if (r == null) {
        rep(b, "L003", n.span, $"malformed float literal (or its exponent is beyond ±100000)");
        return error_expr(b, n.span);
    }
    const lit = rat_expr(b, b.at(n.span), r);
    if (expected != null and expected.!.is_float()) return land_rat(b, lit, expected.!, r);
    return lit;
}

// 没定类型的小数常量（值放在 World.consts 里）
pub fn rat_expr(b: *Body, span: Span, r: math.RatBig) *hir.Expr {
    const p = mem.create(b.al(), math.RatBig).!;
    p.* = r;
    return mk_at(b, b.tt().untyped_float_t, span, .{ .rat = p });
}

// 没定类型的常量（整数或小数）的精确值
pub fn rat_of(b: *Body, e: *const hir.Expr) math.RatBig {
    if (e.data == .rat) return e.data.rat.*;
    const a = &b.x.c.w.consts;
    const v: i512 = if (e.data == .int) e.data.int else 0;
    return .{ .num = math.IntBig.init(a, v), .den = math.IntBig.init(a, 1 as i64) };
}

fn int_lit(b: *Body, n: *ast.Node, text: []const u8) *hir.Expr {
    var base: i512 = 10;
    var digits = text;
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'o' or text[1] == 'b')) {
        base = if (text[1] == 'x') 16 else if (text[1] == 'o') 8 else 2;
        digits = text[2..];
    }
    var v: i512 = 0;
    var ok = true;
    for ch in digits {
        if (ch == '_') continue;
        const d: i512 = if (ch >= '0' and ch <= '9') ch - '0' else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10 else 0;
        const m = #checked_mul(v, base);
        if (m == null) {
            ok = false;
            break;
        }
        const found_v = #checked_add(m, d);
        if (found_v == null) {
            ok = false;
            break;
        }
        v = found_v;
    }
    if (!ok) {
        rep(b, "S007", n.span, $"the integer literal is too large (more than 511 bits)");
        return error_expr(b, n.span);
    }
    return mk(b, b.tt().untyped_int_t, n.span, .{ .int = v });
}

fn ident(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    if (probing(b.x.c, name)) probe_names(b.ctx(), b, false); // LSP 的补全
    if (b.find_local(name)) |l| {
        l.used = true;
        if (b.ct_values.get(l)) |v| return mk(b, v.ty, n.span, v.data); // 没定类型的局部常量：值，位置换成这里
        if (b.narrowed(l, n.span)) |v| return v;
        return mk(b, l.ty, n.span, .{ .local = l });
    }
    if (b.parent != null) { // lambda 里用外层的：经上下文
        if (outer_local(b, name, n.span)) |e| {
            // 外层判过不是 null 的局部常量，闭包里也当它的载荷
            if (e.ty.data != .optional or b.keep_optional or !b.outer_present(name)) return e;
            return mk(b, e.ty.data.optional, n.span, .{ .opt_value = .{ .opt = e, .checked = false } });
        }
    }
    if (b.paste) |pf| {
        if (find_pasted(pf, name) != null) {
            rep(b, "S002", n.span, $"'{name}' is the pasted block: it can only be called here (not stored or passed on)");
            return error_expr(b, n.span);
        }
    }
    if (name == "_") {
        rep(b, "S001", n.span, $"'_' discards a value: it can only be assigned to ('_ = f();')");
        return error_expr(b, n.span);
    }
    if (bound(b.x, name)) |v| {
        return switch (v.*) {
            .int => |iv| mk(b, iv.ty, n.span, .{ .int = iv.v as i512 }),
            .bool_ => |x| mk(b, b.tt().bool_t, n.span, .{ .bool_ = x }),
            .str => |s| mk_at(b, b.tt().slice(b.tt().u8_t(), true), if (s.at.end > s.at.begin) s.at else b.at(n.span), .{ .str = s.text }), // 位置是调用处的字面量
            .ty => |t| type_value(b, t, n.span),
            .expr => mk(b, v.expr.ty, n.span, v.expr.data), // 绑定的常量（结构体这些）：照它的值
        };
    }
    if (member_here(b.x, name)) |m| {
        if (m.kind == .type) return type_value(b, m.ty, n.span);
        return if (m.global) |g| global_ref(b, g, n.span) else error_expr(b, n.span);
    }
    if (lookup(b.x.c, name, b.at(n.span))) |s| {
        if (s.kind == .global) resolve(b.x.c, s);
        switch (s.kind) {
            .global => {
                const g = s.global ?? return error_expr(b, n.span);
                deprecated_use(b.x.c, decl_deprecated(s.decl), name, b.at(n.span));
                return global_ref(b, g, n.span);
            },
            .ctor => rep(b, "S026", n.span, $"'{name}' is generic: give its parameters, e.g. '{name}(…)'"),
            .fn_ => {
                if (s.generic) {
                    rep(b, "S026", n.span, $"'{name}' is generic and can't be used as a value; call it");
                } else {
                    resolve(b.x.c, s);
                    const func = s.func ?? return error_expr(b, n.span);
                    return fn_value_of(b, func, name, n.span, expected);
                }
            },
            .type => {
                resolve(b.x.c, s);
                return type_value(b, s.ty, n.span);
            },
            .builtin_module, .module => rep(b, "S002", n.span, $"'{name}' is a module, not a value"),
            .alias => {},
        }
        return error_expr(b, n.span);
    }
    if (b.tt().builtin(name)) |t| return type_value(b, t, n.span); // i32 当值
    rep(b, "S001", n.span, $"unknown name '{name}'");
    return error_expr(b, n.span);
}

// 模块里的名字当值（geo.counter、#field(geo, "counter")）：别的模块 pub 的全局变量；geo.dot 函数当值；geo.Vec2 类型当值
pub fn module_member_value(b: *Body, m: *Symbol, base: *ast.Node, name: []const u8, span: ast.Span, name_span: ast.Span, expected: ?*Type) *hir.Expr {
    const s = module_member(b.x, m, base, name, name_span, false) ?? return error_expr(b, span);
    switch (s.kind) {
        .global => {
            const g = s.global ?? return error_expr(b, span);
            deprecated_use(b.x.c, decl_deprecated(s.decl), name, b.at(span));
            return global_ref(b, g, span);
        },
        .fn_ => {
            if (s.generic) {
                rep(b, "S026", span, $"'{name}' is generic; it can't be used as a value (call it, or wrap the call in a lambda)");
                return error_expr(b, span);
            }
            resolve(&b.x.c.w.mods[s.owner], s);
            const func = s.func ?? return error_expr(b, span);
            return fn_value_of(b, func, name, span, expected);
        },
        .module, .builtin_module => rep(b, "S002", span, $"'{name}' is a module, not a value"),
        .type => return type_value(b, s.ty, span),
        else => rep(b, "S002", span, $"'{name}' is a type, not a value"),
    }
    return error_expr(b, span);
}

// 类型上取成员当值（T.名字、#field(T, 名字)）：Color.green、Shape.none；Pool(u8).made：类型里的常量、变量；S.Out：类型里的类型；
// Vec2.add：类型上的函数（self 是第一个参数）
pub fn type_member_value(b: *Body, t: *Type, name: []const u8, span: ast.Span, name_span: ast.Span, expected: ?*Type) *hir.Expr {
    if (is_err(t)) return error_expr(b, span);
    if (type_member(b.x.c.w, t, name)) |m| {
        if (m.kind == .type) return type_value(b, m.ty, span);
        return if (m.global) |g| global_ref(b, g, span) else error_expr(b, span);
    }
    switch (t.data) {
        .enum_ => |et| {
            if (et.member_index(name) != null) return enum_member(b, t, name, span);
        },
        .union_ => |ut| {
            if (ut.variant_index(name) != null) return union_void(b, t, name, span);
        },
        else => {},
    }
    if (t.named() != null) {
        if (method_of(b.x.c.w, t, name)) |m| return fn_value_of(b, m, name, span, expected);
    }
    rep(b, "S012", name_span, $"'{tname(b, t)}' has no member '{name}'");
    return error_expr(b, span);
}

// 读一个全局变量；没定类型的模块常量不生成变量，读到的地方直接是它的值
fn global_ref(b: *Body, g: *hir.Global, span: ast.Span) *hir.Expr {
    const t = g.ty;
    if (t == null) return error_expr(b, span); // 只解析声明（不查函数体、初值）时没写类型的是空的
    if (t.is_untyped()) { // 没定类型的常量总带着算好的初值
        const init = g.init.!;
        return mk(b, init.ty, span, init.data);
    }
    return mk(b, t, span, .{ .global = g });
}

// .名字：期望的类型是枚举时是它的成员、联合时是不带载荷的变体；不是成员时是声明字面量（类型里这个类型的常量，syntax.md 第 5.4 节）
fn enum_lit(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    if (probing(b.x.c, name)) probe_type(b.x.c, expected, true); // .探针：期望的类型的成员、变体、常量
    const t = expected;
    if (t == null) {
        rep(b, "S006", n.span, $"'.{name}' needs a type to land on: write 'Type.{name}' or give the variable a type");
        return error_expr(b, n.span);
    }
    switch (t.data) {
        .optional => |inner| { // ?E 上的 .red：落到 E 再包成可选（同 Zig）
            if (inner.data != .optional) return coerce(b, enum_lit(b, n, name, inner), t);
        },
        .error_union => |eu| return coerce(b, enum_lit(b, n, name, eu.payload), t), // E!T 上的 .red：落到 T 再包
        .enum_ => |et| {
            if (et.member_index(name) == null and type_member(b.x.c.w, t, name) != null) return decl_const(b, t, n, name);
            return enum_member(b, t, name, n.span);
        },
        .union_ => |ut| {
            if (ut.variant_index(name) == null and type_member(b.x.c.w, t, name) != null) return decl_const(b, t, n, name);
            return union_void(b, t, name, n.span);
        },
        .struct_ => return decl_const(b, t, n, name),
        else => {},
    }
    if (!is_err(t)) rep(b, "S002", n.span, $"'.{name}' is an enum member, but {tname(b, t)} is expected");
    return error_expr(b, n.span);
}

// .compact：类型里这个类型的常量
fn decl_const(b: *Body, t: *Type, n: *ast.Node, name: []const u8) *hir.Expr {
    const m = type_member(b.x.c.w, t, name);
    if (m != null and m.!.kind == .global and m.!.global != null and m.!.global.!.ty == t and (m.!.is_pub or m.!.owner == b.x.c.unit)) return global_ref(b, m.!.global.!, n.span);
    rep(b, "S012", n.span, $"'{tname(b, t)}' has no pub constant '{name}' of type {tname(b, t)}");
    return error_expr(b, n.span);
}

// 声明字面量找的类型：期望的类型（?T / E!T 看 T）
pub fn decl_target(expected: ?*Type) ?*Type {
    var t = expected ?? return null;
    if (t.data == .optional) t = t.data.optional;
    if (t.data == .error_union) t = t.data.error_union.payload;
    return if (t.named() != null) t else null;
}

// .make(…)：期望的类型里返回（或者就是）这个类型的 pub 函数
pub fn decl_fn(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) ?*hir.Function {
    const t = decl_target(expected);
    if (t == null) {
        if (expected == null) {
            rep(b, "S006", n.span, $"'.{name}(…)' needs a type to land on: write 'Type.{name}(…)' or give the variable a type");
        } else if (!is_err(expected.!)) {
            rep(b, "S002", n.span, $"'.{name}(…)' calls a function of the expected type, and {tname(b, expected.!)} has none");
        }
        return null;
    }
    const f = method_of(b.x.c.w, t, name);
    const ok = f != null and f.!.ty != null and yields(f.!.ty.!.data.function.ret, t) and (f.!.unit == b.x.c.unit or f.!.decl.is_pub);
    if (!ok) {
        rep(b, "S012", n.span, $"'{tname(b, t)}' has no pub function '{name}' returning {tname(b, t)}");
        return null;
    }
    return f;
}

// 返回（或者就是）这个类型：T、?T、E!T
fn yields(r: *Type, t: *Type) bool {
    if (r == t) return true;
    if (r.data == .optional) return r.data.optional == t;
    if (r.data == .error_union) return r.data.error_union.payload == t;
    return false;
}

// ---------------------------------------------------------------- 运算

fn arith_op(k: Tok) ?hir.BinOp {
    return switch (k) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .plus_pipe => .add_sat,
        .minus_pipe => .sub_sat,
        .star_pipe => .mul_sat,
        .slash => .div,
        .percent => .rem,
        .plus_percent => .add_wrap,
        .minus_percent => .sub_wrap,
        .star_percent => .mul_wrap,
        .amp => .band,
        .pipe => .bor,
        .caret => .bxor,
        else => null,
    };
}

fn cmp_op(k: Tok) ?hir.CmpOp {
    return switch (k) {
        .eq_eq => .eq,
        .bang_eq => .ne,
        .lt => .lt,
        .lt_eq => .le,
        .gt => .gt,
        .gt_eq => .ge,
        else => null,
    };
}

const op_names = [_][]const u8{ "+", "-", "*", "/", "%", "+%", "-%", "*%", "&", "|", "^", "<<", ">>" };

pub fn arith_ok(b: *Body, op: hir.BinOp, t: *Type, span: ast.Span) bool {
    if (is_err(t)) return false;
    const is_int = t.is_int() or t.data == .untyped_int;
    const is_float = t.is_float() or t.data == .untyped_float;
    const float_ok = op == .add or op == .sub or op == .mul or op == .div;
    if (is_int or (is_float and float_ok) or (t.is_decimal() and (float_ok or op == .rem)) or t.is_fixed()) return true; // 定点哪些能用在 fixed_binary 里查
    const what = if (float_ok) "numbers" else "integers";
    const i = op as usize;
    const name = if (i < op_names.len) op_names[i] else "the operator";
    rep(b, "S002", span, $"'{name}' needs {what}, found {tname(b, t)}");
    return false;
}

// 普通和复合加减对 [*]T 都按元素计数。只允许能无损落到 usize 的无符号量。
pub fn pointer_offset(b: *Body, node: *ast.Node) *hir.Expr {
    const amount = check(b, node, null);
    if (amount.ty.is_untyped() or (amount.ty.is_int() and !amount.ty.data.int.is_signed)) return coerce(b, amount, b.tt().usize_t());
    if (!is_err(amount.ty)) rep(b, "S002", node.span, $"a [*]T moves by an unsigned integer (usize), found {tname(b, amount.ty)}");
    return error_expr(b, node.span);
}

// 移位的位数：无符号整数（字面量落成 u32）；常量的不能超过位宽（饱和的不查）
pub fn shift_amount(b: *Body, e0: *hir.Expr, lhs: *Type, saturating: bool) *hir.Expr {
    var e = e0;
    if (e.ty.data == .untyped_int) e = coerce(b, e, b.tt().int_t(32, false, false));
    if (!e.ty.is_int() or e.ty.data.int.is_signed) {
        if (!is_err(e.ty)) b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"the shift amount must be an unsigned integer, found {tname(b, e.ty)}").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (lhs.is_int() and !saturating and e.data == .int) {
        const bits = lhs.data.int.bits;
        if (e.data.int >= (bits as i512)) {
            b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"shifting {tname(b, lhs)} by {e.data.int} bits (must be less than {bits})").!);
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
    }
    return e;
}

// 两个没落地的整数常量直接算（溢出 512 位报 S007）
fn fold_untyped(b: *Body, op: hir.BinOp, x: i512, y: i512, span: ast.Span) *hir.Expr {
    if ((op == .div or op == .rem) and y == 0) {
        rep(b, "S007", span, $"division by zero in a constant expression");
        return error_expr(b, span);
    }
    const r: ?i512 = switch (op) {
        .add, .add_wrap, .add_sat => #checked_add(x, y),
        .sub, .sub_wrap, .sub_sat => #checked_sub(x, y),
        .mul, .mul_wrap, .mul_sat => #checked_mul(x, y),
        .div => if (x == i512_min and y == -1) null else x / y,
        .rem => if (y == -1) 0 else x % y,
        .band => x & y,
        .bor => x | y,
        .bxor => x ^ y,
        .shl, .shl_sat => if (y < 0 or y >= 511) null else shl_checked(x, y as u9),
        .shr => if (y >= 511) (if (x < 0) -1 else 0) else x >> (y as u9),
        .pow => pow_checked(x, y),
    };
    const v = r;
    if (v == null) {
        rep(b, "S007", span, $"the constant expression overflows");
        return error_expr(b, span);
    }
    return mk(b, b.tt().untyped_int_t, span, .{ .int = v });
}

const i512_min: i512 = -(1 << 510) * 2;

// x ** y（y >= 0）：平方乘，溢出 512 位给 null
fn pow_checked(x: i512, y: i512) ?i512 {
    if (y < 0) return null;
    if (x == 0) return if (y == 0) 1 else 0;
    if (x == 1) return 1;
    if (x == -1) return if (y & 1 == 0) 1 else -1;
    if (y > 511) return null;
    var r: i512 = 1;
    var p = x;
    var k = y;
    while (true) {
        if (k & 1 != 0) r = #checked_mul(r, p) ?? return null;
        k >>= 1;
        if (k == 0) return r;
        p = #checked_mul(p, p) ?? return null;
    }
}

// 符号先查用户重载，再用有明确类型约束的全局含义（syntax.md 第 6.4 节）。
fn symbol_binary(b: *Body, n: *ast.Node, bin: ast.Binary) *hir.Expr {
    const name = fmt.alloc_print(b.al(), $"operator{tok_text(bin.op)}").!;
    const x = check(b, bin.lhs, null);
    if (is_err(x.ty)) {
        mark_used_in(b, bin.rhs);
        return error_expr(b, n.span);
    }
    if (flags_enum(x.ty) and (bin.rhs.data == .enum_lit or bin.rhs.data == .anon_init) and (bin.op == .u_cup or bin.op == .u_cap or bin.op == .u_oplus)) {
        const y = expr(b, bin.rhs, x.ty);
        if (is_err(y.ty)) return error_expr(b, n.span);
        return op_binary(b, name, x, null, y, n.span, bin.op_span);
    }
    return op_binary(b, name, x, bin.rhs, null, n.span, bin.op_span);
}

// x |> f(a) 就是 f(x, a)、x |> f 就是 f(x)（syntax.md 第 6.4 节）：造出那个调用照普通的查（方法、泛型、回调、try 都照旧）
fn pipe(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type) *hir.Expr {
    const call = piped(b.al(), bin.lhs, bin.rhs, n.span);
    if (call == null) {
        rep(b, "S002", bin.rhs.span, $"'|>' puts the left side in as the first argument of a call: write 'x |> f(a)' (that's 'f(x, a)') or 'x |> f'");
        mark_used_in(b, bin.lhs);
        mark_used_in(b, bin.rhs);
        return error_expr(b, n.span);
    }
    return check(b, call, expected);
}

fn piped(a: mem.Allocator, lhs: *ast.Node, rhs: *ast.Node, span: ast.Span) ?*ast.Node {
    const node = mem.create(a, ast.Node).!;
    switch (rhs.data) {
        .call => |c| node.* = .{ .span, .data = .{ .call = .{ .callee = c.callee, .args = with_first(a, lhs, c.args) } } },
        .builtin_call => |c| node.* = .{ .span, .data = .{ .builtin_call = .{ .name = c.name, .args = with_first(a, lhs, c.args), .keep = c.keep, .has_keep = c.has_keep } } },
        .ident, .field => node.* = .{ .span, .data = .{ .call = .{ .callee = rhs, .args = with_first(a, lhs, &.{}) } } },
        else => return null,
    }
    return node;
}

fn with_first(a: mem.Allocator, first: *ast.Node, rest: []*ast.Node) []*ast.Node {
    const out = mem.alloc(a, *ast.Node, rest.len + 1).!;
    out[0] = first;
    for r, i in rest, [0..) { out[i + 1] = r; }
    return out;
}

// 能做内建的 ** 的：整数、浮点、没定类型的数、浮点的向量
fn pow_operand(t: *Type) bool {
    return t.is_int() or t.is_float() or t.data == .untyped_int or t.data == .untyped_float or (t.data == .vector and types.scalar_of(t).is_float());
}

// 浮点的 ** 的整数指数：最多 32 位（llvm.powi 的指数是 i32）
fn powi_exponent(t: *Type) bool {
    return t.is_int() and (t.data.int.bits < 32 or (t.data.int.bits == 32 and t.data.int.is_signed));
}

// a ** b（syntax.md 第 6.4 节）：整数（指数是无符号整数，平方乘，溢出同 *）、浮点（指数是浮点走 llvm.pow，是整数走 llvm.powi）、
// 浮点的向量（逐个分量）；两边都是没定类型的常量时精确地算；别的按类型里写的、模块里的 operator** 找
fn power(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    const name = "operator**";
    const hint: ?*Type = if (expected != null) (if (expected.is_int() or expected.is_float() or (expected.data == .vector and types.scalar_of(expected).is_float())) expected else null) else null;
    var x = check(b, bin.lhs, operand_hint(bin.lhs, hint));
    if (is_err(x.ty)) {
        mark_used_in(b, bin.rhs);
        return error_expr(b, n.span);
    }
    if (!pow_operand(x.ty)) return op_binary(b, name, x, bin.rhs, null, n.span, bin.op_span);
    var y = check(b, bin.rhs, null);
    if (is_err(y.ty)) return error_expr(b, n.span);
    if (!pow_operand(y.ty)) return op_binary(b, name, x, null, y, n.span, bin.op_span); // 2 ** m：右边的类型里的
    if (x.ty.is_untyped()) {
        if (x.ty.data == .untyped_int and y.ty.data == .untyped_int and y.data == .int and y.data.int >= 0) {
            return fold_untyped(b, .pow, x.data.int, y.data.int, n.span);
        }
        if (y.ty.data == .untyped_int and y.data == .int) return rat_power(b, x, y.data.int, n.span); // 2 ** -1 是 0.5、0.1 ** 2 是 0.01（精确）
        // 底数落地：要的类型，不然跟着浮点的指数，小数的底数、指数当 f64；整数的底数配有类型的整数指数要写类型（同移位）
        const by_y: ?*Type = if (y.ty.is_float() or y.ty.data == .vector) y.ty else if (x.ty.data == .untyped_float or y.ty.data == .untyped_float) tt.f64_t() else null;
        const lands = hint ?? by_y;
        const t = lands;
        if (t == null) {
            rep(b, "S006", bin.lhs.span, $"the base needs a type: write '({n_text(b, bin.lhs.span)} as u64) ** n'");
            return error_expr(b, n.span);
        }
        x = if (t.data == .vector) broadcast(b, x, t) else coerce(b, x, t);
        if (is_err(x.ty)) return error_expr(b, n.span);
    }
    if (types.scalar_of(x.ty).is_int()) {
        if (y.ty.data == .untyped_int) {
            if (y.data == .int and y.data.int < 0) {
                rep(b, "S007", bin.rhs.span, $"a negative power of an integer isn't an integer: compute in floats ('x as f64')");
                return error_expr(b, n.span);
            }
            y = coerce(b, y, tt.int_t(32, false, false));
        } else if (!y.ty.is_int() or y.ty.data.int.is_signed) {
            if (y.ty.is_int()) {
                rep(b, "S002", bin.rhs.span, $"the exponent of an integer power is an unsigned integer, found {tname(b, y.ty)}");
            } else {
                rep(b, "S002", bin.rhs.span, $"an integer to a float power: convert the base ('x as f64')");
            }
            return error_expr(b, n.span);
        }
        if (is_err(y.ty)) return error_expr(b, n.span);
        return mk(b, x.ty, n.span, .{ .binary = .{ .op = .pow, .lhs = x, .rhs = y } });
    }
    if (y.ty.data == .untyped_int or powi_exponent(y.ty)) { // 浮点的整数次幂：llvm.powi（x ** 2 优化成 x * x）
        y = coerce(b, y, tt.int_t(32, true, false));
        if (is_err(y.ty)) return error_expr(b, n.span);
        return intrinsic(b, x.ty, n.span, .powi, &.{ x, y });
    }
    if (y.ty.is_int()) {
        rep(b, "S002", bin.rhs.span, $"the exponent of a float power is a float or an integer of up to 32 bits: write 'n as i32' or 'n as f64'");
        return error_expr(b, n.span);
    }
    // f128 的 pow 调 C 库的 powf128：只有 glibc 有（同 #pow）；f80 的调 powl，long double 不是 x87 的目标上算错
    const target = b.x.c.w.opts.target;
    if (target.is_x86() and !target.x87_long_double() and types.scalar_of(x.ty).data.float == .f80) {
        rep(b, "S002", bin.op_span, $"'**' on f80 calls the C library's powl, whose long double on {target.name()} is binary128, not x87's 80 bits; compute in f64 or f128");
        return error_expr(b, n.span);
    }
    if (!target.has_quad_math() and types.scalar_of(x.ty).data.float == .f128) {
        const instead = if (target.arch == .x86_64) "f80 or f64" else "f64";
        rep(b, "S002", bin.op_span, $"'**' on f128 calls the C library's powf128, which {target.no_quad_math()} doesn't have (x86_64's glibc does); compute in {instead}, or use an integer exponent");
        return error_expr(b, n.span);
    }
    y = if (x.ty.data == .vector) broadcast(b, y, x.ty) else coerce(b, y, x.ty);
    if (is_err(y.ty)) return error_expr(b, n.span);
    return intrinsic(b, x.ty, n.span, .pow, &.{ x, y });
}

// 没定类型的常量的整数次幂：精确的有理数（指数太大的要写类型）
fn rat_power(b: *Body, x: *hir.Expr, e: i512, span: ast.Span) *hir.Expr {
    if (e > 4096 or e < -4096) {
        rep(b, "S007", span, $"the exponent is too large for an exact constant: give the base a type ('(x as f64) ** n')");
        return error_expr(b, span);
    }
    const a = &b.x.c.w.consts;
    const one = math.RatBig{ .num = math.IntBig.init(a, 1 as i64), .den = math.IntBig.init(a, 1 as i64) };
    var r = one;
    var p = rat_of(b, x);
    var k = if (e < 0) -e else e;
    while (k > 0) {
        if (k & 1 != 0) r = r.mul(p);
        k >>= 1;
        if (k > 0) p = p.mul(p);
    }
    if (e < 0) {
        if (r.is_zero()) {
            rep(b, "S007", span, $"division by zero (zero to a negative power)");
            return error_expr(b, span);
        }
        r = one.div(r);
    }
    return rat_expr(b, b.at(span), r);
}

fn shl_checked(x: i512, n: u9) ?i512 {
    const r = x << n;
    return if (r >> n == x) r else null;
}

// a ++ b：编译期拼字符串、数组（syntax.md 第 8 节，同 Zig）：两边都要编译期就知道，结果是常量；
// 运行时拼要分配，写 fmt.alloc_print / List（看得出在哪里分配）
fn concat(b: *Body, n: *ast.Node, bin: ast.Binary) *hir.Expr {
    const x = ct_value(b, check(b, bin.lhs, null));
    const y = ct_value(b, check(b, bin.rhs, null));
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, n.span);
    if (x.data == .str and y.data == .str) return mk(b, x.ty, n.span, .{ .str = fmt.alloc_print(b.al(), $"{x.data.str}{y.data.str}").! });
    if (x.data == .array_init and y.data == .array_init and is_constant(x) and is_constant(y)) {
        const ea = x.ty.data.array.elem;
        if (ea != y.ty.data.array.elem) {
            rep(b, "S002", bin.op_span, $"'++' joins arrays of the same element type: {tname(b, x.ty)} and {tname(b, y.ty)}");
            return error_expr(b, n.span);
        }
        var items: List(*hir.Expr) = .{};
        items.append_slice(b.al(), x.data.array_init).!;
        items.append_slice(b.al(), y.data.array_init).!;
        return mk(b, b.tt().array(ea, items.items.len), n.span, .{ .array_init = items.to_owned_slice(b.al()).! });
    }
    rep(b, "S002", bin.op_span, $"'++' joins strings and arrays known when compiling, found {tname(b, x.ty)} and {tname(b, y.ty)} (at run time it allocates: use fmt.alloc_print or a List)");
    return error_expr(b, n.span);
}

fn binary(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type) *hir.Expr {
    const k = bin.op;
    const tt = b.tt();
    if (k == .kw_is) return choice_test(b, n, check(b, bin.lhs, null), bin.rhs, .eq);
    if (k == .kw_orelse) return orelse_expr(b, n, bin);
    if (k == .kw_and or k == .kw_or) {
        const x = expr(b, bin.lhs, tt.bool_t);
        // 左边编译期就知道、已经定了结果（false and / true or）：右边不查也不生成（同 Zig；和编译期就知道条件的 if 一样只查走得到的）
        const k0 = ct_value(b, x);
        if (k0.data == .bool_ and k0.data.bool_ == (k == .kw_or)) {
            mark_used_in(b, bin.rhs); // 右边出现的变量算用过
            shadow_expr(b, bin.rhs); // 语言服务器仍然索引短路右侧的引用，不生成运行时代码。
            return k0;
        }
        // 右边只在左边为真（and）/ 假（or）时才算：按这个收窄
        const saved = b.facts.items.len;
        b.assume_choice(x, k == .kw_and);
        const y = expr(b, bin.rhs, tt.bool_t);
        b.facts.items = b.facts.items[0..saved];
        return mk(b, tt.bool_t, n.span, .{ .logical = .{ .is_and = k == .kw_and, .lhs = x, .rhs = y } });
    }
    if (cmp_op(k)) |c| return compare(b, n, bin, c);
    if (k == .shl or k == .shr or k == .shl_pipe) {
        const sop: hir.BinOp = if (k == .shl) .shl else if (k == .shl_pipe) .shl_sat else .shr;
        const sname = fmt.alloc_print(b.al(), $"operator{tok_text(k)}").!;
        var x = check(b, bin.lhs, null);
        if (op_type(x.ty, &.{sname}) != null) return op_binary(b, sname, x, bin.rhs, null, n.span, bin.op_span);
        const y = check(b, bin.rhs, null);
        if (op_type(y.ty, &.{sname}) != null) return op_binary(b, sname, x, null, y, n.span, bin.op_span);
        if (x.ty.data == .vector or y.ty.data == .vector) return vector_binary(b, sop, x, y, n.span, bin.op_span);
        if (x.ty.data == .untyped_int) {
            if (y.ty.data == .untyped_int and y.data == .int) return fold_untyped(b, sop, x.data.int, y.data.int, n.span);
            const t = expected;
            if (t == null) {
                rep(b, "S006", bin.lhs.span, $"the shifted literal needs a type: write '(1 as u32) << n'");
                return error_expr(b, n.span);
            }
            if (!t.is_int()) {
                rep(b, "S006", bin.lhs.span, $"the shifted literal needs a type: write '(1 as u32) << n'");
                return error_expr(b, n.span);
            }
            x = coerce(b, x, t);
            if (is_err(x.ty)) return error_expr(b, n.span);
        }
        if (!arith_ok(b, sop, x.ty, bin.op_span)) return error_expr(b, n.span);
        return mk(b, x.ty, n.span, .{ .binary = .{ .op = sop, .lhs = x, .rhs = shift_amount(b, y, x.ty, sop == .shl_sat) } });
    }
    if (k == .plus_plus) return concat(b, n, bin);
    if (k == .pipe_gt) return pipe(b, n, bin, expected);
    if (k == .star_star) return power(b, n, bin, expected);
    const op = arith_op(k);
    if (op == null) return symbol_binary(b, n, bin); // 比较、逻辑、移位、++、orelse 上面都处理了，剩下的是算术和新符号
    const hint: ?*Type = if (expected != null) (if (expected.is_int() or expected.is_float() or flags_enum(expected)) expected else null) else null;
    const opname = fmt.alloc_print(b.al(), $"operator{tok_text(k)}").!;
    var x = check(b, bin.lhs, operand_hint(bin.lhs, hint));
    if (op_type(x.ty, &.{opname}) != null) return op_binary(b, opname, x, bin.rhs, null, n.span, bin.op_span);
    if (x.ty.data == .vector) return vector_binary(b, op, x, check(b, bin.rhs, x.ty), n.span, bin.op_span); // 向量 / 矩阵：另一边是标量时广播
    if (flags_enum(x.ty)) { // 位标志：| & ^
        if (op != .bor and op != .band and op != .bxor) {
            rep(b, "S002", bin.op_span, $"'{tok_text(k)}' doesn't apply to flags (use | & ^)");
            return error_expr(b, n.span);
        }
        const y = expr(b, bin.rhs, x.ty);
        if (is_err(y.ty)) return error_expr(b, n.span);
        return mk(b, x.ty, n.span, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
    }
    if (x.ty.data == .pointer and x.ty.data.pointer.many and (op == .add or op == .sub)) { // [*]T + n / [*]T - n：按元素挪（不查越界，同 C）
        const y = pointer_offset(b, bin.rhs);
        if (is_err(y.ty)) return error_expr(b, n.span);
        return mk(b, x.ty, n.span, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
    }
    const wrap = op == .add_wrap or op == .sub_wrap or op == .mul_wrap;
    if (wrap and x.ty.data == .untyped_int and hint != null and hint.!.is_int()) x = coerce(b, x, hint.!);
    if (!x.ty.is_untyped() and !arith_ok(b, op, x.ty, bin.op_span)) {
        mark_used_in(b, bin.rhs); // 左边错了也不查右边：右边用到的变量照样算用过（不连带报“没用过”）
        return error_expr(b, n.span);
    }
    var y = check(b, bin.rhs, if (x.ty.is_untyped()) operand_hint(bin.rhs, hint) else x.ty);
    if (y.ty.data == .vector) return vector_binary(b, op, x, y, n.span, bin.op_span); // 2.0 * v
    if (op_type(y.ty, &.{opname}) != null) return op_binary(b, opname, x, null, y, n.span, bin.op_span); // 2 * v
    if (x.ty.is_decimal() or y.ty.is_decimal()) return decimal_binary(b, op, x, y, n.span, bin.op_span); // 十进制：调 std.core.decimal
    if (x.ty.is_fixed() or y.ty.is_fixed()) return fixed_binary(b, op, x, y, n.span, bin.op_span); // 定点：raw 上的整数运算、smul.fix / sdiv.fix
    if (!unify(b, &x, &y, bin.op_span)) return error_expr(b, n.span);
    if (!arith_ok(b, op, x.ty, bin.op_span)) return error_expr(b, n.span);
    if (x.ty.data == .untyped_int) return fold_untyped(b, op, x.data.int, y.data.int, n.span);
    if (x.ty.data == .untyped_float) { // 精确地算（数的类型 ②）
        const p = rat_of(b, x);
        const q = rat_of(b, y);
        if (op == .div and q.is_zero()) {
            rep(b, "S007", bin.rhs.span, $"division by zero");
            return error_expr(b, n.span);
        }
        const r = switch (op) {
            .add => p.add(q),
            .sub => p.sub(q),
            .mul => p.mul(q),
            .div => p.div(q),
            else => p,
        };
        return rat_expr(b, b.at(n.span), r);
    }
    if ((op == .div or op == .rem) and x.ty.is_int() and y.data == .int and y.data.int == 0) {
        rep(b, "S007", bin.rhs.span, $"division by zero");
        return error_expr(b, n.span);
    }
    return mk(b, x.ty, n.span, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

// 运算的一边要的类型：要的是浮点、这一边只是字面量（和它们的 + - * /、取负）时不给——先按没定类型的常量精确地算完，
// 整个落地时只舍入一次（数的类型 ②，同 Go：const x: f64 = 0.1 + 0.2 是 0.3）；别的照旧给（#sqrt(2.0) * k 这类要知道类型）
fn operand_hint(n: *ast.Node, hint: ?*Type) ?*Type {
    const t = hint ?? return null;
    return if (t.is_float() and literal_tree(n)) null else t;
}

fn literal_tree(n: *ast.Node) bool {
    return switch (n.data) {
        .int_lit, .float_lit => true,
        .unary => |u| u.op == .minus and literal_tree(u.operand),
        .binary => |x| (x.op == .plus or x.op == .minus or x.op == .star or x.op == .slash or x.op == .star_star) and literal_tree(x.lhs) and literal_tree(x.rhs),
        else => false,
    };
}

// 带标签的联合上的 .名字：是哪个变体、它的标签值；不是这种写法或没有这个变体返回 null（报过了）
pub fn tagged_variant(b: *Body, ty: *Type, item: *ast.Node, variant: *u32) ?*hir.Expr {
    const ut = ty.data.union_;
    const name = item.data.enum_lit;
    const i = ut.variant_index(name);
    if (i == null) {
        rep(b, "S012", item.span, $"'{ut.named.display}' has no variant '{name}'");
        return null;
    }
    member_use(b, .{ .begin = item.span.end - name.len as u32, .end = item.span.end }, ty, name, false);
    variant.* = i as u32;
    const tag_t = ut.tag.!;
    return mk(b, tag_t, item.span, .{ .int = tag_t.data.enum_.members.items[i].value as i512 });
}

// ---------------------------------------------------------------- 普通枚举当错误抛、接（errors.md）
// 每个成员占一个错误编号，名字是“模块.枚举.成员”：追踪、#error_name 和别的错误一样。

pub fn throwable(t: *const Type) bool {
    return t.data == .enum_ and t.error_base == null and !t.data.enum_.flags;
}

fn member_error(b: *Body, t: *Type, i: usize, ty: *Type, span: ast.Span) *hir.Expr {
    const name = fmt.alloc_print(b.al(), $"{t.named().!.name}.{t.data.enum_.members.items[i].name}").!;
    b.x.c.w.note_error(name);
    return mk(b, ty, span, .{ .error_const = name });
}

fn member_value(b: *Body, t: *Type, i: usize, span: ast.Span) *hir.Expr {
    return mk(b, t, span, .{ .int = t.data.enum_.members.items[i].value as i512 });
}

fn equals(b: *Body, a: *hir.Expr, c: *hir.Expr, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().bool_t, span, .{ .compare = .{ .op = .eq, .lhs = a, .rhs = c } });
}

// throw 枚举值：按值选出它的错误编号
pub fn enum_to_error(b: *Body, value: *hir.Expr, span: ast.Span) *hir.Expr {
    const t = value.ty;
    const et = b.tt().any_error();
    const count = t.data.enum_.members.items.len;
    const tmp = hidden_local(b, "__thrown", t, span);
    const pre = new_block(b, span);
    pre.stmts.push(b.al(), var_stmt(b, span, tmp, value)).!;
    var chosen = member_error(b, t, count - 1, et, span);
    var i = count - 1;
    while (i > 0) {
        i -= 1;
        const hit = equals(b, local_ref(b, tmp, span), member_value(b, t, i, span), span);
        chosen = mk(b, et, span, .{ .if_expr = .{ .cond = hit, .then = member_error(b, t, i, et, span), .otherwise = chosen } });
    }
    return stmt_expr(b, et, span, pre, chosen);
}

// e is 枚举：是不是它的某个成员抛出来的
pub fn error_is(b: *Body, error_ref: *hir.Expr, t: *Type, span: ast.Span) *hir.Expr {
    var any = equals(b, error_ref, member_error(b, t, 0, error_ref.ty, span), span);
    var i: usize = 1;
    while (i < t.data.enum_.members.items.len) : (i += 1) {
        const next = equals(b, error_ref, member_error(b, t, i, error_ref.ty, span), span);
        any = mk(b, b.tt().bool_t, span, .{ .logical = .{ .is_and = false, .lhs = any, .rhs = next } });
    }
    return any;
}

// 已经确认过是 t 的成员：取回枚举值
pub fn error_to_enum(b: *Body, error_ref: *hir.Expr, t: *Type, span: ast.Span) *hir.Expr {
    const count = t.data.enum_.members.items.len;
    var chosen = member_value(b, t, count - 1, span);
    var i = count - 1;
    while (i > 0) {
        i -= 1;
        const hit = equals(b, error_ref, member_error(b, t, i, error_ref.ty, span), span);
        chosen = mk(b, t, span, .{ .if_expr = .{ .cond = hit, .then = member_value(b, t, i, span), .otherwise = chosen } });
    }
    return chosen;
}

fn choice_test(b: *Body, n: *ast.Node, value: *hir.Expr, item: *ast.Node, op: hir.CmpOp) *hir.Expr {
    if (value.ty.data == .error_set and op == .eq) {
        const t = resolve_type(b.ctx(), item);
        if (!throwable(t) or t.data.enum_.members.items.len == 0) {
            if (!is_err(t)) rep(b, "S002", item.span, $"an error 'is' only a plain enum, not {tname(b, t)}");
            return error_expr(b, n.span);
        }
        const tmp = hidden_local(b, "__is", value.ty, n.span);
        const pre = new_block(b, n.span);
        pre.stmts.push(b.al(), var_stmt(b, n.span, tmp, value)).!;
        return stmt_expr(b, b.tt().bool_t, n.span, pre, error_is(b, local_ref(b, tmp, n.span), t, item.span));
    }
    if (value.ty.data == .union_ and !value.ty.data.union_.choice and value.ty.data.union_.tag != null and item.data == .enum_lit) {
        var at: u32 = 0;
        const v = tagged_variant(b, value.ty, item, &at) ?? return error_expr(b, n.span);
        const tag = mk_at(b, value.ty.data.union_.tag.!, value.span, .{ .tag_of = value });
        return mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op, .lhs = tag, .rhs = v } });
    }
    if (value.ty.data != .union_ or !value.ty.data.union_.choice) {
        if (!is_err(value.ty)) rep(b, "S002", n.span, $"'is' needs a union, found {tname(b, value.ty)}");
        return error_expr(b, n.span);
    }
    const u = value.ty.data.union_;
    const i = choice_index(b, u, item) ?? return error_expr(b, n.span);
    const tag_t = u.tag.!;
    const tag = mk_at(b, tag_t, value.span, .{ .tag_of = value });
    const v = mk(b, tag_t, item.span, .{ .int = i as i512 });
    return mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op, .lhs = tag, .rhs = v } });
}

fn compare(b: *Body, n: *ast.Node, bin: ast.Binary, c: hir.CmpOp) *hir.Expr {
    const tt = b.tt();
    const eq_ne = c == .eq or c == .ne;
    const false_ = mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    if (eq_ne and (bin.lhs.data == .null_lit or bin.rhs.data == .null_lit)) { // x == null 就是“没有值”
        const other = if (bin.lhs.data == .null_lit) bin.rhs else bin.lhs;
        const o = check_optional(b, other);
        if (o.ty.data == .union_ and o.ty.data.union_.choice) return choice_test(b, n, o, if (bin.lhs.data == .null_lit) bin.lhs else bin.rhs, c);
        if (o.ty.data != .optional) {
            if (!is_err(o.ty)) rep(b, "S002", bin.op_span, $"only an optional can be compared with 'null', found {tname(b, o.ty)}");
            return false_;
        }
        const has = mk(b, tt.bool_t, n.span, .{ .opt_has = o });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = has, .rhs = false_ } });
    }
    // .名字 跟着另一边的类型：在左边时先查右边（算的先后照旧是先左后右）
    const swapped = (bin.lhs.data == .enum_lit and bin.rhs.data != .enum_lit) or (bin.lhs.data == .error_lit and bin.rhs.data != .error_lit);
    const first = if (swapped) bin.rhs else bin.lhs;
    const second = if (swapped) bin.lhs else bin.rhs;
    var x = check(b, first, null);
    if (x.ty.data == .union_ and second.data == .enum_lit and eq_ne) { // s == .none：比标签
        const ut = x.ty.data.union_;
        const name = second.data.enum_lit;
        const i = ut.variant_index(name);
        if (i == null) {
            rep(b, "S012", second.span, $"'{ut.named.display}' has no variant '{name}'");
            return false_;
        }
        member_use(b, .{ .begin = second.span.end - name.len as u32, .end = second.span.end }, x.ty, name, false);
        const tag_t = ut.tag.!;
        const tag = mk_at(b, tag_t, x.span, .{ .tag_of = x });
        const v = mk(b, tag_t, second.span, .{ .int = tag_t.data.enum_.members.items[i].value as i512 });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = tag, .rhs = v } });
    }
    if (eq_ne and !swapped and packed_struct(x.ty) and !x.ty.named().!.ops.contains("operator==")) { // packed struct：整个整数比
        const y = expr(b, second, x.ty);
        if (is_err(y.ty)) return false_;
        const w = bits_type(b, x.ty);
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = to_bits(b, x, w), .rhs = to_bits(b, y, w) } });
    }
    const opname = fmt.alloc_print(b.al(), $"operator{n_text(b, bin.op_span)}").!;
    if (eq_ne and !swapped and x.ty.data == .struct_ and x.ty.data.struct_.structural()) return struct_eq(b, bin.op, x, second, n.span, bin.op_span); // 元组：逐个元素比
    const derive_from: []const u8 = if (eq_ne) "operator==" else "operator<";
    if (!swapped and op_type(x.ty, &.{ opname, derive_from }) != null) return op_compare(b, bin.op, x, second, n.span, bin.op_span); // 重载的比较（写了的，或者从 == / < 推出来的）
    var y = check(b, second, if (x.ty.is_untyped()) null else x.ty);
    if (!swapped and op_type(y.ty, &.{opname}) != null) return op_binary(b, opname, x, null, y, n.span, bin.op_span);
    if (swapped) {
        const z = x;
        x = y;
        y = z;
        if (x.ty.error_base == y.ty) y = coerce(b, y, x.ty) else if (y.ty.error_base == x.ty) x = coerce(b, x, y.ty);
    }
    if (x.ty.data == .vector or y.ty.data == .vector) return vector_compare(b, c, x, y, n.span, bin.op_span); // 得到 bool 向量
    // ?*T 和 ?*T / *T 比地址：可选的指针就是可空的指针，没有值的是 null（同 Zig、C 里比两个指针）
    const o: ?*Type = if (x.ty.is_optional_pointer()) x.ty else if (y.ty.is_optional_pointer()) y.ty else null;
    if (eq_ne and o != null) {
        const ot = o.!;
        const same_x = x.ty == ot or x.ty == ot.data.optional;
        const same_y = y.ty == ot or y.ty == ot.data.optional;
        if (same_x and same_y) return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = coerce(b, x, ot), .rhs = coerce(b, y, ot) } });
    }
    if (x.ty.is_decimal() or y.ty.is_decimal()) return decimal_compare(b, c, x, y, n.span, bin.op_span); // 按值比
    if (x.ty.is_fixed() or y.ty.is_fixed()) return fixed_compare(b, c, x, y, n.span, bin.op_span);
    if (!unify(b, &x, &y, bin.op_span)) return false_;
    const t = x.ty;
    if (eq_ne and t.data == .meta) { // f.type == i32：类型在编译期比
        if (x.data == .type_value and y.data == .type_value) return mk(b, tt.bool_t, n.span, .{ .bool_ = (x.data.type_value == y.data.type_value) == (c == .eq) });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } }); // 类型函数里 type 的变量：解释器比
    }
    const ok = t.is_numeric() or (eq_ne and (t.data == .bool_ or t.data == .pointer or t.data == .enum_ or t.data == .error_set or types.is_string(t)));
    if (!ok) {
        rep(b, "S002", bin.op_span, $"can't compare {tname(b, t)} with '{n_text(b, bin.op_span)}'");
        return false_;
    }
    if (t.is_untyped()) { // 两个没定类型的常量比较：落成 i64 / f64 再比（#expect 照样打出两边的值）；落不下精确值的
        // （很大的整数、f64 写不出的小数）编译期精确地比（数的类型 ②）
        const to = if (t.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t();
        if (!exact_in(b, x, to) or !exact_in(b, y, to)) {
            if (x.data == .int and y.data == .int) return mk(b, tt.bool_t, n.span, .{ .bool_ = cmp_holds(c, if (x.data.int < y.data.int) -1 else if (x.data.int > y.data.int) 1 else 0) });
            if ((x.data == .int or x.data == .rat) and (y.data == .int or y.data == .rat)) return mk(b, tt.bool_t, n.span, .{ .bool_ = cmp_holds(c, rat_of(b, x).cmp(rat_of(b, y))) });
        }
        x = coerce(b, x, to);
        y = coerce(b, y, to);
    }
    return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } });
}

// 没定类型的常量 e 落到 to（i64 或 f64）上不丢值
fn exact_in(b: *Body, e: *const hir.Expr, to: *Type) bool {
    if (e.data == .int) return if (to.is_int()) fits(e.data.int, to) else (e.data.int as f64) as i512 == e.data.int;
    if (e.data != .rat) return true;
    const r = e.data.rat.*;
    const back = math.RatBig.init(&b.x.c.w.consts, r.to_f64()) ?? return false;
    return back.cmp(r) == 0;
}

// a 和 b 比出来是 order（-1 / 0 / 1）时，c 成不成立
fn cmp_holds(c: hir.CmpOp, order: i32) bool {
    return switch (c) {
        .eq => order == 0,
        .ne => order != 0,
        .lt => order < 0,
        .le => order <= 0,
        .gt => order > 0,
        .ge => order >= 0,
    };
}

// if 当值（syntax.md 第 9 节）：要有 else；条件编译期就知道时只查走得到的那支；一支是 null、没有期望的类型时另一支的类型包成可选（同 Zig）
fn if_value(b: *Body, n: *ast.Node, i: ast.If, expected0: ?*Type) *hir.Expr {
    b.runtime_depth += 1;
    const tt = b.tt();
    var expected = expected0;
    const other = i.otherwise;
    if (other == null) {
        rep(b, "S002", n.span, $"'if' used as a value needs an 'else'");
        const outcome: *hir.Expr = error_expr(b, n.span);
        b.runtime_depth -= 1;
        return outcome;
    }
    const pre = new_block(b, n.span);
    const then_hint = branch_hint(b, i.then); // 两边是块时第一句的 #branch_hint
    const else_hint = branch_hint(b, other);
    var cond: *hir.Expr = undefined;
    var payload: ?*hir.Expr = null;
    var err: ?*hir.Expr = null;
    if (i.capture != null or i.else_capture != null) {
        cond = cond_capture(b, i.cond, i.capture, i.else_capture, pre, &payload, &err) ?? mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    } else {
        cond = expr(b, i.cond, tt.bool_t);
        const k = ct_value(b, cond);
        if (k.data == .bool_) { // 条件编译期就知道（builtin.os == .windows、常量）：同 if 语句，只查走得到的那支
            mark_used_in(b, if (k.data.bool_) other else i.then);
            shadow_expr(b, if (k.data.bool_) other else i.then);
            const v = check(b, if (k.data.bool_) i.then else other, expected);
            const outcome: *hir.Expr = if (expected) |t| coerce(b, v, t) else v;
            b.runtime_depth -= 1;
            return outcome;
        }
    }
    // then 的捕获只在 then 里，else 的只在 else 里
    const tb = new_block(b, i.then.span);
    const ebk = new_block(b, other.span);
    const then_null = expected == null and i.then.data == .null_lit and other.data != .null_lit;
    var x: *hir.Expr = undefined;
    var y: *hir.Expr = undefined;
    if (then_null) { // null 在 then 那支：先查 else 那支，拿它的类型
        y = if_branch(b, cond, false, other, i.else_capture, err, ebk, null);
        if (!is_err(y.ty) and !y.ty.is_untyped() and y.ty.data != .noreturn) expected = optional_of(b, y.ty);
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected);
    } else {
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected);
        const open = x.ty.is_untyped() or x.ty.data == .noreturn;
        if (expected == null and !open and other.data == .null_lit) expected = optional_of(b, x.ty);
        y = if_branch(b, cond, false, other, i.else_capture, err, ebk, if (expected) |t| t else if (open) null else x.ty);
    }
    if (expected) |t| {
        x = coerce(b, x, t);
        y = coerce(b, y, t);
    } else if (!unify(b, &x, &y, n.span)) {
        const outcome: *hir.Expr = error_expr(b, n.span);
        b.runtime_depth -= 1;
        return outcome;
    }
    const ty = if (x.ty.data == .noreturn) y.ty else x.ty;
    if (ty.is_untyped()) {
        rep(b, "S006", n.span, $"both branches are literals; the 'if' needs a type to land on");
        const outcome: *hir.Expr = error_expr(b, n.span);
        b.runtime_depth -= 1;
        return outcome;
    }
    if (tb.stmts.items.len != 0) x = stmt_expr(b, x.ty, i.then.span, tb, x);
    if (ebk.stmts.items.len != 0) y = stmt_expr(b, y.ty, other.span, ebk, y);
    const res = mk(b, ty, n.span, .{ .if_expr = .{ .cond = hinted(b, cond, then_hint, else_hint, i.cond.span), .then = x, .otherwise = y } });
    const outcome: *hir.Expr = with_pre(b, pre, res, n.span);
    b.runtime_depth -= 1;
    return outcome;
}

// if 当值的一支：捕获绑在它自己的作用域里
fn if_branch(b: *Body, cond: *hir.Expr, yes: bool, node: *ast.Node, cap: ?*ast.Capture, v: ?*hir.Expr, into: *hir.Block, want: ?*Type) *hir.Expr {
    b.push_scope();
    b.assume_choice(cond, yes);
    if (cap != null) bind_capture(b, cap, v, into);
    const e = check(b, node, want);
    b.pop_scope();
    return e;
}

// 包成可选（已经是可选的、走不到末尾的、没落地的照旧）
fn optional_of(b: *Body, t: *Type) *Type {
    if (is_err(t) or t.data == .noreturn or t.is_untyped() or t.data == .optional) return t;
    return b.tt().optional(t);
}

pub fn n_text(b: *Body, s: ast.Span) []const u8 {
    return b.x.c.src().text[s.begin..s.end];
}

fn unary(b: *Body, n: *ast.Node, u: ast.Unary, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    switch (u.op) {
        .bang => {
            const v = check(b, u.operand, if (expected != null and expected.!.data == .vector) expected else tt.bool_t);
            if (v.data == .type_value) return type_value(b, bang_type(b.ctx(), v.data.type_value, u.operand, u.operand.span), n.span);
            if (v.ty.data == .vector and v.ty.data.vector.elem.data == .bool_) return mk(b, v.ty, n.span, .{ .unary = .{ .op = .not, .operand = v } }); // 掩码取反
            const e = coerce(b, v, tt.bool_t);
            if (e.data == .bool_) return mk(b, tt.bool_t, n.span, .{ .bool_ = !e.data.bool_ });
            return mk(b, tt.bool_t, n.span, .{ .unary = .{ .op = .not, .operand = e } });
        },
        .minus, .minus_percent => {
            const e = check(b, u.operand, expected);
            if (e.ty.data == .untyped_int) {
                const v = #checked_sub(0 as i512, e.data.int);
                if (v == null) {
                    rep(b, "S007", n.span, $"the constant expression overflows");
                    return error_expr(b, n.span);
                }
                return mk(b, e.ty, n.span, .{ .int = v });
            }
            if (e.ty.data == .untyped_float) return rat_expr(b, b.at(n.span), rat_of(b, e).negate());
            if (e.ty.is_decimal()) return decimal_negate(b, e, n.span);
            if (e.ty.is_fixed()) return fixed_negate(b, e, n.span);
            if (e.ty.data == .vector) { // 向量按分量取负
                const el = e.ty.data.vector.elem;
                if (el.is_float() or (el.is_int() and (el.data.int.is_signed or u.op == .minus_percent))) {
                    return mk(b, e.ty, n.span, .{ .unary = .{ .op = if (u.op == .minus) .neg else .neg_wrap, .operand = e } });
                }
                rep(b, "S002", n.span, $"can't negate {tname(b, e.ty)}");
                return error_expr(b, n.span);
            }
            if (op_type(e.ty, &.{"operator-"})) |t| {
                if (u.op == .minus) return op_unary(b, "operator-", t, e, n.span);
            }
            if (is_err(e.ty)) return e;
            if (e.ty.is_int() and e.ty.data.int.is_signed or e.ty.is_float()) {
                return mk(b, e.ty, n.span, .{ .unary = .{ .op = if (u.op == .minus) .neg else .neg_wrap, .operand = e } });
            }
            if (e.ty.is_int()) {
                rep(b, "S002", n.span, $"can't negate an unsigned integer ({tname(b, e.ty)}); write '0 -% x' to wrap");
            } else {
                rep(b, "S002", n.span, $"can't negate {tname(b, e.ty)}");
            }
            return error_expr(b, n.span);
        },
        .tilde => {
            var e = check(b, u.operand, expected);
            if (e.ty.data == .untyped_int) {
                if (expected != null and expected.!.is_int()) {
                    e = coerce(b, e, expected.!);
                } else if (e.data == .int) { // 没定类型的常量（同 Go 的 ^x）：按无限位的补码取反，~5 是 -6；落到哪个类型上再查装不装得下
                    return mk(b, e.ty, n.span, .{ .int = -e.data.int - 1 });
                } else {
                    rep(b, "S006", n.span, $"give the operand of '~' a type: '~(x as u32)'");
                    return error_expr(b, n.span);
                }
            }
            if (e.ty.data == .vector and e.ty.data.vector.elem.is_int()) return mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
            if (op_type(e.ty, &.{"operator~"})) |t| return op_unary(b, "operator~", t, e, n.span);
            if (flags_enum(e.ty)) { // ~a：只留定义了的位
                const inv = mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
                return mk(b, e.ty, n.span, .{ .binary = .{ .op = .band, .lhs = inv, .rhs = mk(b, e.ty, n.span, .{ .int = all_flags(e.ty) }) } });
            }
            if (!e.ty.is_int()) {
                if (!is_err(e.ty)) rep(b, "S002", n.span, $"'~' needs an integer, found {tname(b, e.ty)}");
                return error_expr(b, n.span);
            }
            return mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
        },
        .amp => { // &x：取地址
            if (u.operand.data == .anon_init) {
                // &.{} / &.{ 1, 2 }：常量的切片；要的是 ?[]T、E![]T 时照里面的切片做（外面那层由调用方的 coerce 包上）
                var want = expected;
                if (want != null and want.!.data == .error_union) want = want.!.data.error_union.payload;
                if (want != null and want.!.data == .optional) want = want.!.data.optional;
                if (want != null and want.!.data == .slice) return slice_literal(b, u.operand, want.!, n.span);
                if (want != null and want.!.data == .pointer and !want.!.data.pointer.many) return pointer_literal(b, u.operand, want.!, n.span);
                rep(b, "S006", u.operand.span, $"'&.{{ … }}' needs to know what it points at: pass it where a '*T' or a slice is expected, or write '&T{{ … }}'");
                return error_expr(b, n.span);
            }
            if (u.operand.data == .typed_init) return typed_literal_addr(b, u.operand, n.span); // &T{ … }：栈上的临时值
            const e = check(b, u.operand, null);
            if (is_err(e.ty)) return e;
            if (unaligned_place(e)) {
                rep(b, "S016", n.span, $"can't take the address of a field of a '@layout(.packed)' struct: it may be unaligned");
                return error_expr(b, n.span);
            }
            if (b.bit_fields.get(e)) |bf| { // 位字段、一位没有地址
                const what = if (bf.is_flag) "a flag" else "a bit field of a packed struct";
                rep(b, "S016", n.span, $"can't take the address of {what}: it's a few bits of an integer");
                return error_expr(b, n.span);
            }
            if (!is_place(e)) {
                rep(b, "S016", u.operand.span, $"can't take the address of this value: only of variables, fields and elements");
                return error_expr(b, n.span);
            }
            if (e.data == .local) e.data.local.used = true;
            return mk(b, tt.pointer_of(.{ .elem = e.ty, .is_const = !is_mutable(e), .many = false, .zero_end = false, .is_volatile = hir.is_volatile(e) }), n.span, .{ .addr_of = e });
        },
        .caret => { // ^n 只在下标、切片的一头
            rep(b, "S002", n.span, $"'^n' counts from the end: it only goes in an index or a slice bound ('xs[^1]', 'xs[1..^1]')");
            return error_expr(b, n.span);
        },
        else => unreachable, // 解析器只给上面这几种前缀运算符
    }
}

// &.{ … } 落到切片上（syntax.md 第 2.1 节）：元素都是常量、要的是 []const T 时做成常量数组再切（生成时是一个私有的常量全局）；
// 别的（有运行时的值、要可改的 []T）在函数的栈上放一个数组再切，同在这句前面写 `var t = [N]T{ … };` 再 `&t`
fn slice_literal(b: *Body, lit: *ast.Node, slice_t: *Type, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const sl = slice_t.data.slice;
    const items = lit.data.anon_init;
    var arr = init_value(b, lit, tt.array(sl.elem, items.len), items);
    if (is_err(arr.ty)) return arr;
    if (items.len == 0) return mk(b, slice_t, at, .{ .const_slice = arr });
    // 元素是常量算出来的（&.{ -n, n * 2 }）：先算了，也是常量（要调函数的不在编译时跑）
    if (fold(b, arr, lit.span)) |f| arr = f;
    if (is_constant(arr) and sl.is_const) return mk(b, slice_t, at, .{ .const_slice = arr });
    if (b.func == null) {
        const msg = if (calls_function(arr)) "a global's '&.{ … }' needs constant elements: to run a function when compiling write 'comptime f(…)'" else "a global's '&.{ … }' needs constant elements";
        rep(b, "S016", lit.span, $"{msg}");
        return error_expr(b, at);
    }
    const pre = new_block(b, at);
    const elems = hidden_local(b, "__elems", arr.ty, lit.span);
    elems.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, lit.span, elems, arr)).!;
    const ptr = mk(b, tt.pointer(arr.ty, false, false, false), at, .{ .addr_of = local_ref(b, elems, at) });
    return stmt_expr(b, slice_t, at, pre, coerce(b, ptr, slice_t));
}

// &.{ … } 落到 *T / *const T 上（传给收指针的参数这类）：在函数的栈上放一个 T、取它的地址，同在这句前面写 `var t: T = .{ … };` 再 `&t`
// （活到所在的块结束；存起来带出函数的照 S031 报）
fn pointer_literal(b: *Body, lit: *ast.Node, ptr_t: *Type, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const p = ptr_t.data.pointer;
    const v = init_value(b, lit, p.elem, lit.data.anon_init);
    if (is_err(v.ty)) return v;
    if (b.func == null) {
        rep(b, "S016", lit.span, $"a global can't point at a temporary: declare the value ('const x: T = .{{ … }};') and use '&x'");
        return error_expr(b, at);
    }
    const pre = new_block(b, at);
    const tmp = hidden_local(b, "__lit", p.elem, lit.span);
    tmp.is_mut = !p.is_const;
    pre.stmts.push(b.al(), var_stmt(b, lit.span, tmp, v)).!;
    const addr = mk(b, tt.pointer(p.elem, p.is_const, false, false), at, .{ .addr_of = local_ref(b, tmp, at) });
    return stmt_expr(b, addr.ty, at, pre, addr);
}

// &T{ … }：同 &.{ … } 落在 *T 上（pointer_literal），类型写在字面量上：在函数的栈上放一个临时值、取它的地址（*T，能落到 *const T）
fn typed_literal_addr(b: *Body, lit: *ast.Node, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const v = check(b, lit, null);
    if (is_err(v.ty)) return v;
    if (b.func == null) {
        rep(b, "S016", lit.span, $"a global can't point at a temporary: declare the value ('const x = T{{ … }};') and use '&x'");
        return error_expr(b, at);
    }
    const pre = new_block(b, at);
    const tmp = hidden_local(b, "__lit", v.ty, lit.span);
    tmp.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, lit.span, tmp, v)).!;
    const addr = mk(b, tt.pointer(v.ty, false, false, false), at, .{ .addr_of = local_ref(b, tmp, at) });
    return stmt_expr(b, addr.ty, at, pre, addr);
}

// 写法上是字面量（数、.{ … }、取负的、两支都是字面量的 if / switch）
fn literal_like(n: *ast.Node) bool {
    switch (n.data) {
        .int_lit, .float_lit, .char_lit, .anon_init => return true,
        .unary => |u| return literal_like(u.operand),
        .if_expr => |i| return i.otherwise != null and literal_like(i.then) and literal_like(i.otherwise.!),
        .switch_expr => |sw| {
            for p in sw.prongs {
                if (p.body == null or !literal_like(p.body.!)) return false;
            }
            return true;
        },
        else => return false,
    }
}

fn as_expr(b: *Body, n: *ast.Node, a: ast.AsExpr) *hir.Expr {
    const to = resolve_type(b.ctx(), a.ty);
    // 数和向量：目标类型当期望，字面量落在它上（1 as u64、(if (c) 1 else 0) as i64）；
    // 但 if / switch 的分支不全是字面量时不传：期望会变成对分支的要求（(if (e < 0) -e else e) as u64 的两边是 i32）
    const numeric = to.is_numeric() or to.data == .vector;
    const branches = a.value.data == .if_expr or a.value.data == .switch_expr;
    const e = check(b, a.value, if (to.error_base != null or numeric and (!branches or literal_like(a.value))) to else null);
    const from = e.ty;
    if (is_err(to) or is_err(from)) return error_expr(b, n.span);
    if (from == to) return e;
    if (from.error_base == to or to.error_base == from) return enum_view(b, e, to);
    if (to.data == .interface_) return make_iface(b, e, to, n.span, n_text(b, a.value.span)); // &x as Shape
    if (to.is_fixed() or from.is_fixed()) return fixed_cast(b, e, to, n.span);
    if (to.is_decimal() or from.is_decimal()) return decimal_cast(b, e, to, n.span);
    if (from.data == .vector or to.data == .vector) return vector_cast(b, e, to, n.span);
    var e2 = e;
    var from2 = from;
    if (packed_struct(from)) { // f as u8：整个当整数
        e2 = to_bits(b, e, b.tt().int_t(from.data.struct_.backing.!.data.int.bits, false, false));
        from2 = e2.ty;
        if (from2 == to) return e2;
        if (!to.is_int()) {
            rep(b, "S002", n.span, $"a packed struct converts to an integer, not {tname(b, to)}");
            return error_expr(b, n.span);
        }
        return mk(b, to, n.span, .{ .cast = .{ .kind = .int_resize, .value = e2, .checked = !int_widens(from2, to) } });
    }
    if (packed_struct(to)) { // x as Flags
        if (!from.is_int() and from.data != .untyped_int) {
            rep(b, "S002", n.span, $"a packed struct converts from an integer, not {tname(b, from)}");
            return error_expr(b, n.span);
        }
        const w = b.tt().int_t(to.data.struct_.backing.!.data.int.bits, false, false);
        const x = if (from == w) e else if (from.data == .untyped_int) coerce(b, e, w) else mk(b, w, n.span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = true } });
        return mk(b, to, n.span, .{ .cast = .{ .kind = .reinterpret, .value = x } });
    }
    if (from.data == .untyped_float and to.is_int()) { // 浮点常量转整数：编译期向 0 取整（同运行时的 fptosi），装不下报 S007
        const v = rat_of(b, e).trunc().to(i512);
        if (v == null) {
            rep(b, "S007", n.span, $"the constant doesn't fit in {tname(b, to)}");
            return error_expr(b, n.span);
        }
        return coerce(b, mk(b, b.tt().untyped_int_t, n.span, .{ .int = v }), to);
    }
    if (to.data == .enum_ and (from.is_int() or from.data == .untyped_int)) { // 整数 → 枚举：常量在编译期查是不是一个成员的值，别的 debug 档查
        const et = to.data.enum_;
        if (const_int(e)) |v| {
            for m in et.members.items {
                if (m.value as i512 == v) return mk(b, to, n.span, .{ .int = v });
            }
            rep(b, "S007", a.value.span, $"{v} is not a value of {et.named.display}");
            return error_expr(b, n.span);
        }
        return mk(b, to, n.span, .{ .cast = .{ .kind = .int_to_enum, .value = e, .checked = true } });
    }
    if (from.data == .enum_ and to.is_int()) {
        return mk(b, to, n.span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(from.data.enum_.tag.!, to) } });
    }
    if (from.is_untyped()) return coerce(b, e, to);
    if (from.is_int() and to.is_int()) return mk(b, to, n.span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(from, to) } });
    if (from.is_int() and to.is_float()) return mk(b, to, n.span, .{ .cast = .{ .kind = .int_to_float, .value = e } });
    if (from.is_float() and to.is_int()) return mk(b, to, n.span, .{ .cast = .{ .kind = .float_to_int, .value = e } });
    if (from.is_float() and to.is_float()) {
        if (!float_resize_ok(b, from, to, b.at(n.span))) return error_expr(b, n.span);
        return mk(b, to, n.span, .{ .cast = .{ .kind = .float_resize, .value = e } });
    }
    if (from.data == .bool_ and to.is_int()) return mk(b, to, n.span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
    if (from.data == .pointer and to.data == .pointer) {
        if (from.data.pointer.is_const and !to.data.pointer.is_const) {
            rep(b, "S002", n.span, $"'as' can't drop const from a pointer");
            return error_expr(b, n.span);
        }
        if (from.data.pointer.is_volatile and !to.data.pointer.is_volatile) {
            rep(b, "S002", n.span, $"'as' can't drop volatile from a pointer");
            return error_expr(b, n.span);
        }
        return mk(b, to, n.span, .{ .cast = .{ .kind = .ptr_cast, .value = e } });
    }
    if (from.data == .slice and to.data == .slice) {
        const fs = from.data.slice;
        const ts = to.data.slice;
        if (ts.elem == fs.elem and (ts.is_const or !fs.is_const)) return mk(b, to, n.span, .{ .cast = .{ .kind = .slice_to_const, .value = e } });
    }
    const c = coerce(b, e, to);
    return if (c.ty == to) c else error_expr(b, n.span);
}

// ---------------------------------------------------------------- 位字段和位标志（syntax.md 第 5.1、7.1 节）：packed struct 的字段、@flags 的一位
// 读写在这里就展开成整数的移位、掩码；生成时 packed struct 就是它底下的整数

pub fn flags_enum(t: *const Type) bool {
    return t.data == .enum_ and t.data.enum_.flags;
}

pub fn packed_struct(t: *const Type) bool {
    return t.data == .struct_ and t.data.struct_.backing != null;
}

// 地址可能没对齐的位置：@layout(.packed) 结构体的字段（和它里面的元素）
pub fn unaligned_place(e: *hir.Expr) bool {
    return switch (e.data) {
        .field => |f| (f.base.ty.data == .struct_ and f.base.ty.data.struct_.byte_packed) or unaligned_place(f.base),
        .index => |ix| types.elems_inline(ix.base.ty) and unaligned_place(ix.base),
        else => false,
    };
}

// 一个位字段（读它的表达式记在 Body.bit_fields 里：赋值、取地址时认出来）
pub const BitField = struct { base: *hir.Expr, ty: *Type, off: u32, is_flag: bool };

// 按位运算用的无符号整数：packed struct 的底下整数、@flags 的标签
fn bits_type(b: *Body, t: *Type) *Type {
    if (packed_struct(t)) return b.tt().int_t(t.data.struct_.backing.!.data.int.bits, false, false);
    return t.data.enum_.tag.!;
}

fn low_bits(n: u32) i512 {
    return if (n >= 511) -1 else ((1 as i512) << (n as u9)) - 1;
}

fn uconst(b: *Body, w: *Type, v: i512, s: ast.Span) *hir.Expr {
    return mk(b, w, s, .{ .int = v & low_bits(w.data.int.bits) });
}

fn bitop(b: *Body, w: *Type, op: hir.BinOp, x: *hir.Expr, y: *hir.Expr, s: ast.Span) *hir.Expr {
    return mk(b, w, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

// 一个值的位，放大 / 截到 w：packed struct → 它的整数、bool → 0 / 1、枚举和有符号的整数按无符号的位
fn to_bits(b: *Body, v0: *hir.Expr, w: *Type) *hir.Expr {
    var v = v0;
    const t = v.ty;
    const tt = b.tt();
    if (t.data == .bool_) return mk_at(b, w, v.span, .{ .cast = .{ .kind = .bool_to_int, .value = v } });
    const u = tt.int_t(packed_bits(t), false, false);
    if (packed_struct(t)) {
        v = mk_at(b, u, v.span, .{ .cast = .{ .kind = .reinterpret, .value = v } });
    } else if (t != u) {
        v = mk_at(b, u, v.span, .{ .cast = .{ .kind = .int_resize, .value = v } }); // 同宽：只是换个看法
    }
    if (u != w) v = mk_at(b, w, v.span, .{ .cast = .{ .kind = .int_resize, .value = v } }); // 无符号：零扩展或截断
    return v;
}

// 从 w 位的整数里取出第 off 位起的 n 位，变成 ft
fn from_bits(b: *Body, x0: *hir.Expr, ft: *Type, off: u32, s: ast.Span) *hir.Expr {
    var x = x0;
    const w = x.ty;
    const tt = b.tt();
    const n = packed_bits(ft);
    if (off != 0) x = bitop(b, w, .shr, x, uconst(b, w, off, s), s);
    if (n < w.data.int.bits) x = bitop(b, w, .band, x, uconst(b, w, low_bits(n), s), s);
    if (ft.data == .bool_) return mk(b, tt.bool_t, s, .{ .compare = .{ .op = .ne, .lhs = x, .rhs = uconst(b, w, 0, s) } });
    const u = tt.int_t(n, false, false);
    if (u != w) x = mk(b, u, s, .{ .cast = .{ .kind = .int_resize, .value = x } });
    if (packed_struct(ft)) return mk(b, ft, s, .{ .cast = .{ .kind = .reinterpret, .value = x } });
    if (ft.data == .enum_) return mk(b, ft, s, .{ .cast = .{ .kind = .int_to_enum, .value = x } });
    return if (ft == u) x else mk(b, ft, s, .{ .cast = .{ .kind = .int_resize, .value = x } });
}

// w 位的整数变回 packed struct / @flags 枚举
fn bits_back(b: *Body, x: *hir.Expr, t: *Type, s: ast.Span) *hir.Expr {
    return mk(b, t, s, .{ .cast = .{ .kind = if (packed_struct(t)) .reinterpret else .int_to_enum, .value = x } });
}

fn bit_read(b: *Body, base: *hir.Expr, ft: *Type, off: u32, is_flag: bool, s: ast.Span) *hir.Expr {
    const r = from_bits(b, to_bits(b, base, bits_type(b, base.ty)), ft, off, s);
    b.bit_fields.put(b.al(), r, .{ .base, .ty = ft, .off, .is_flag }).!;
    return r;
}

// 给一个字段 / 一位赋值：旧的位清掉、新的放进去，整个写回去（位置不简单时先取地址存起来）
pub fn bit_assign(b: *Body, n: *ast.Node, a: ast.Assign, bf: BitField) ?*hir.Stmt {
    const base = bf.base;
    const what = if (bf.is_flag) "a flag" else "a field of a packed struct";
    if (!is_place(base)) {
        rep(b, "S016", a.lhs.span, $"can't assign to {what} of a temporary value; store it in a variable first");
        return null;
    }
    if (!is_mutable(base)) {
        rep(b, "S009", a.lhs.span, $"can't assign to a constant (declare it with 'var', or reach it through a *T pointer)");
        return null;
    }
    if (a.op != .eq and bf.is_flag) {
        rep(b, "S002", n.span, $"a flag is a bool: set it with '='");
        return null;
    }
    const s = n.span;
    const blk = new_block(b, s);
    var place = base;
    if (base.data != .local and base.data != .global) {
        const addr = addr_of(b, base, n_span(b, base));
        const l = hidden_local(b, "__bits", addr.ty, n_span(b, base));
        blk.stmts.push(b.al(), var_stmt(b, n_span(b, base), l, addr)).!;
        place = mk_at(b, base.ty, base.span, .{ .deref = local_ref(b, l, n_span(b, base)) });
    }
    const w = bits_type(b, base.ty);
    var v: *hir.Expr = undefined;
    if (a.op == .eq) {
        v = expr(b, a.rhs, bf.ty);
    } else { // f.level += 1：读出来算完再写
        const op = compound_op(a.op);
        if (op == null) {
            rep(b, "S002", s, $"'{tok_text(a.op)}' isn't a compound assignment");
            return null;
        }
        const old = from_bits(b, to_bits(b, place, w), bf.ty, bf.off, s);
        const rhs = expr(b, a.rhs, bf.ty);
        if (!arith_ok(b, op, bf.ty, s)) return null;
        v = mk(b, bf.ty, s, .{ .binary = .{ .op, .lhs = old, .rhs } });
    }
    if (is_err(v.ty)) return null;
    const n_bits = packed_bits(bf.ty);
    const mask = low_bits(n_bits) << (bf.off as u9);
    const cleared = bitop(b, w, .band, to_bits(b, place, w), uconst(b, w, ~mask, s), s);
    var set = to_bits(b, v, w);
    if (bf.off != 0) set = bitop(b, w, .shl, set, uconst(b, w, bf.off, s), s);
    const joined = bitop(b, w, .bor, cleared, set, s);
    blk.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = place, .rhs = bits_back(b, joined, base.ty, s) } })).!;
    if (blk.stmts.items.len == 1) return blk.stmts.items[0];
    return st(b, s, .{ .block = blk });
}

// packed struct 的字面量：字段按位或起来；都是常量时直接算成一个常量（全局变量的初值要它）
fn packed_value(b: *Body, t: *Type, fields: []*hir.Expr, s: ast.Span) *hir.Expr {
    const si = t.data.struct_;
    const w = bits_type(b, t);
    var folded: i512 = 0;
    var all_const = true;
    var acc: ?*hir.Expr = null;
    for f, i in fields, [0..) {
        if (is_err(f.ty)) return error_expr(b, s);
        const off = si.bit_offset.items[i];
        const n = packed_bits(si.fields.items[i].ty);
        const c: ?i512 = if (f.data == .bool_) (if (f.data.bool_) 1 else 0) else const_int(f);
        if (c != null) {
            folded |= (c & low_bits(n)) << (off as u9);
        } else {
            all_const = false;
        }
        var x = to_bits(b, f, w);
        if (off != 0) x = bitop(b, w, .shl, x, uconst(b, w, off, s), s);
        acc = if (acc) |prev| bitop(b, w, .bor, prev, x, s) else x;
    }
    if (all_const) return mk(b, t, s, .{ .int = folded & low_bits(w.data.int.bits) });
    return bits_back(b, acc ?? uconst(b, w, 0, s), t, s);
}

// .{ .shift, .alt }：列出来的成员的位或起来；.{} 是全不选
fn flags_value(b: *Body, t: *Type, items: []ast.InitItem, s: ast.Span) *hir.Expr {
    const et = t.data.enum_;
    var v: i512 = 0;
    for it in items {
        const el = it.value;
        if (it.name.len != 0 or it.spread or el.data != .enum_lit) {
            const first = if (et.members.items.len == 0) "a" else et.members.items[0].name;
            rep(b, "S002", el.span, $"a flags literal lists members: '.{{ .{first}, … }}'");
            return error_expr(b, s);
        }
        const i = et.member_index(el.data.enum_lit);
        if (i == null) {
            rep(b, "S012", el.span, $"'{et.named.display}' has no member '{el.data.enum_lit}'");
            return error_expr(b, s);
        }
        v |= et.members.items[i].value as i512;
    }
    return mk(b, t, s, .{ .int = v });
}

// 所有成员的位（~a 只留定义了的位）
fn all_flags(t: *Type) i512 {
    var all: i512 = 0;
    for m in t.data.enum_.members.items { all |= m.value as i512; }
    return all;
}

// ---------------------------------------------------------------- 字段、下标、切片

// n 的成员链里最里面（最左边）那一环还没处理的 ?.
fn pending_opt_link(b: *Body, n0: *ast.Node) ?*ast.Node {
    var found: ?*ast.Node = null;
    var n = n0;
    while (true) {
        switch (n.data) {
            .field => |f| {
                if (f.opt and !b.chain_base.contains(n)) found = n;
                n = f.base;
            },
            .call => |c| n = c.callee,
            .index => |ix| n = ix.base,
            .slice => |se| n = se.base,
            .unwrap, .deref, .unwrap_error => |x| n = x,
            else => return found,
        }
    }
}

// a?.b.c：a 先算、存进隐藏变量，有值时链接着在它的值上走，没有值时整条是 null；
// 链的末尾本来就是可选的不再包一层，是 void 的（w?.flush()）整条是一句语句
fn opt_chain(b: *Body, n: *ast.Node, link: *ast.Node) *hir.Expr {
    const tt = b.tt();
    const lf = link.data.field;
    const o = check_optional(b, lf.base);
    if (o.ty.data != .optional) {
        if (!is_err(o.ty)) {
            rep(b, "S002", lf.name_span, $"'?.' needs an optional on the left, found {tname(b, o.ty)} (write '.')");
            if (b.x.c.text_before(b.at(lf.name_span), "?.")) |q| b.x.c.fix("write '.'", q, ".");
        }
        b.chain_base.put(b.al(), link, error_expr(b, lf.base.span)).!; // 报过了：链接着查、不连着报
        const r = check(b, n, null);
        _ = b.chain_base.remove(link);
        return r;
    }
    const tmp = hidden_local(b, "__opt", o.ty, lf.base.span);
    b.chain_base.put(b.al(), link, mk(b, o.ty.data.optional, lf.base.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, lf.base.span), .checked = false } })).!;
    var r = check(b, n, null);
    _ = b.chain_base.remove(link);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, lf.base.span, tmp, o)).!;
    const has = mk(b, tt.bool_t, n.span, .{ .opt_has = local_ref(b, tmp, lf.base.span) });
    if (r.ty.data == .void_ or r.ty.data == .noreturn or is_err(r.ty)) {
        pre.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = has, .then = st(b, n.span, .{ .expr = r }), .otherwise = null } })).!;
        return stmt_expr(b, if (is_err(r.ty)) r.ty else tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    }
    if (r.ty.is_untyped()) r = coerce(b, r, if (r.ty.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t());
    const rt = if (r.ty.data == .optional) r.ty else tt.optional(r.ty);
    const some = if (r.ty == rt) r else mk(b, rt, n.span, .{ .opt_wrap = r });
    const res = mk(b, rt, n.span, .{ .if_expr = .{ .cond = has, .then = some, .otherwise = mk(b, rt, n.span, .opt_none) } });
    return stmt_expr(b, rt, n.span, pre, res);
}

// f.name 的左边：?. 链里已经取出来的值，或者照常查（n 是这个字段节点）
pub fn field_base(b: *Body, n: *ast.Node, f: ast.FieldExpr) *hir.Expr {
    return b.chain_base.get(n) ?? check(b, f.base, null);
}

pub fn field(b: *Body, n: *ast.Node, f: ast.FieldExpr, expected: ?*Type) *hir.Expr {
    if (f.name.len == 0) return error_expr(b, n.span); // . 后面不是名字：语法分析报过了
    const name = f.name;
    const probe = probing(b.x.c, name); // LSP 的补全：模块.探针、T.探针、x.探针
    if (is_builtin_module(b.x, f.base)) { // builtin.os
        const v = builtin_member(b, name, n.span, f.name_span);
        if (b.x.c.w.opts.index != null) {
            // builtin 跳到它的 import（import builtin as b 时是 b）
            const imported = if (f.base.data == .ident) lookup(b.x.c, f.base.data.ident, b.at(f.base.span)) else null;
            index_builtin(b.x.c, b.at(f.base.span), builtin_detail, .module, if (imported != null) imported.span else .{});
            if (!is_err(v.ty) and v.data != .type_value) index_builtin(b.x.c, b.at(f.name_span), fmt.alloc_print(b.al(), $"const builtin.{name}: {tname(b, v.ty)}").!, .constant, .{});
        }
        return v;
    }
    if (module_named(b.ctx(), f.base)) |m| {
        if (probe) probe_module(b.x.c, m, false);
        return module_member_value(b, m, f.base, name, n.span, f.name_span, expected);
    }
    if (as_type_name(b.ctx(), f.base)) |t| {
        if (probe) probe_type(b.x.c, t, true);
        return type_member_value(b, t, name, n.span, f.name_span, expected);
    }
    const base = field_base(b, n, f);
    if (probe) probe_type(b.x.c, base.ty, false);
    return member_of(b, base, name, n.span, f.name_span);
}

// 数组长度只取决于类型。纯粹沿变量取字段、解引用时可以直接折叠，
// 下标、解包或调用则保留基址求值及其运行时检查。
fn static_array_base(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global => true,
        .field => |f| static_array_base(f.base),
        .deref => |p| static_array_base(p),
        else => is_constant(e),
    };
}

// v.name（字段、变体的载荷、len、ptr）：经指针的自动解引用；常量的结构体直接折成字段
pub fn member_of(b: *Body, base0: *hir.Expr, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    var base = base0;
    var t = base.ty;
    if (is_err(t)) return error_expr(b, span);
    if (t.data == .optional) {
        rep(b, "S002", name_span, $"this is {tname(b, t)}: write '?.{name}' (null when it's empty) or '.?.{name}'");
        return error_expr(b, span);
    }
    if (t.data == .pointer and !t.data.pointer.many) {
        const e = t.data.pointer.elem;
        if (e.data == .struct_ or e.data == .union_ or e.data == .array or (e.data == .enum_ and e.data.enum_.flags)) {
            base = mk_at(b, e, base.span, .{ .deref = base }); // 经指针取字段：自动解引用
            t = e;
        }
    }
    if (flags_enum(t)) { // m.ctrl：读一位
        const et = t.data.enum_;
        const i = et.member_index(name);
        if (i == null) {
            var names: List(u8) = .{};
            for m, k in et.members.items, [0..) {
                if (k != 0) names.append_slice(b.al(), ", ").!;
                names.append_slice(b.al(), m.name).!;
            }
            rep(b, "S012", name_span, $"'{et.named.display}' has no field '{name}' (its flags: {names.items})");
            const exit_value: *hir.Expr = error_expr(b, span);
            names.deinit(b.al());
            return exit_value;
        }
        return bit_read(b, base, b.tt().bool_t, #ctz(et.members.items[i].value as u128) as u32, true, span);
    }
    switch (t.data) {
        .union_ => |ut| { // s.circle：读载荷，debug 档先查标签
            if (ut.variant_index(name)) |i| {
                member_use(b, name_span, t, name, false);
                const pt = ut.variants.items[i].payload;
                if (pt.data == .void_) {
                    rep(b, "S002", name_span, $"'.{name}' carries no value");
                    return error_expr(b, span);
                }
                return mk(b, pt, span, .{ .payload = .{ .base, .variant = i as u32, .checked = true } });
            }
            if (ut.named.methods.contains(name)) {
                rep(b, "S012", name_span, $"'{name}' is a method; call it: '{name}(…)'");
            } else {
                rep(b, "S012", name_span, $"'{ut.named.display}' has no variant '{name}'");
            }
            return error_expr(b, span);
        },
        .struct_ => |si| {
            if (si.field_index(name) != null) member_use(b, name_span, t, name, false);
            if (si.backing != null) { // f.level：取出那几位
                if (si.field_index(name)) |i| {
                    deprecated_use(b.x.c, si.fields.items[i].deprecated, name, b.at(name_span));
                    return bit_read(b, base, si.fields.items[i].ty, si.bit_offset.items[i], false, span);
                }
            }
            if (si.field_index(name)) |i| {
                deprecated_use(b.x.c, si.fields.items[i].deprecated, name, b.at(name_span));
                if (base.data == .struct_init and is_constant(base) and i < base.data.struct_init.len) return base.data.struct_init[i]; // f.name：编译期就知道
                return mk(b, si.fields.items[i].ty, span, .{ .field = .{ .base, .index = i as u32 } });
            }
            if (si.named.methods.contains(name) or si.named.generic_fns.contains(name)) {
                rep(b, "S012", name_span, $"'{name}' is a method; call it: '{name}(…)'");
            } else {
                rep(b, "S012", name_span, $"'{si.named.display}' has no field '{name}'");
            }
            return error_expr(b, span);
        },
        .gpu_buffer => { // 缓冲没有字段（syntax.md 第 19.2 节）：长度 LLVM 23 的 SPIR-V 后端还取不到（不出 OpArrayLength），当参数传
            if (name == "len") {
                rep(b, "S012", name_span, $"a GPU buffer's length isn't available yet (LLVM's SPIR-V backend doesn't emit OpArrayLength): pass the count as a parameter");
            } else {
                rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'");
            }
            return error_expr(b, span);
        },
        .slice, .array => {
            if (name == "len") {
                index_builtin(b.x.c, b.at(name_span), "len: usize", .field, .{});
                if (t.data == .array and static_array_base(base)) return mk(b, b.tt().usize_t(), span, .{ .int = t.data.array.len as i512 });
                if (base.data == .str) return mk(b, b.tt().usize_t(), span, .{ .int = base.data.str.len as i512 });
                return mk(b, b.tt().usize_t(), span, .{ .len = base });
            }
            if (t.data == .slice and name == "ptr") { // s.ptr：[*]T（[*]const T）；[:0]T 的是 [*:0]T
                const sl = t.data.slice;
                if (b.x.c.w.opts.index != null) index_builtin(b.x.c, b.at(name_span), fmt.alloc_print(b.al(), $"ptr: [*]{tname(b, sl.elem)}").!, .field, .{});
                return mk(b, b.tt().pointer(sl.elem, sl.is_const, true, sl.zero_end), span, .{ .cast = .{ .kind = .slice_ptr, .value = base } });
            }
            rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}' (slices have 'len' and 'ptr', arrays have 'len')");
            return error_expr(b, span);
        },
        .vector => |v| {
            if (v.rows == 0) {
                if (swizzle(b, base, t, name, name_span, span)) |sw| return sw;
            }
        },
        else => {},
    }
    rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'");
    return error_expr(b, span);
}

// builtin.os 这些：编译这个程序的目标和设置
fn builtin_member(b: *Body, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    const tt = b.tt();
    const opts = b.x.c.w.opts;
    if (name == "arch") return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = opts.target.arch_name() });
    if (name == "libc") return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = opts.target.libc_name() });
    if (name == "endian") return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = if (opts.target.big_endian()) "big" else "little" });
    if (name == "os") return mk(b, tt.os_t(), span, .{ .int = switch (opts.target.os) { .windows => 0, .linux => 1, .macos => 2, .android => 3, .vulkan => 4, .none => 5 } });
    if (name == "mode") return mk(b, tt.mode_t(), span, .{ .int = if (opts.release) 1 else 0 });
    if (name == "is_test") return mk(b, tt.bool_t, span, .{ .bool_ = opts.tests });
    if (name == "sanitize") return mk(b, tt.sanitize_t(), span, .{ .int = opts.sanitize });
    if (name == "profile") return mk(b, tt.bool_t, span, .{ .bool_ = opts.profile });
    if (name == "Src") return type_value(b, tt.src_t(), span);
    if (name == "Os") return type_value(b, tt.os_t(), span);
    if (name == "Mode") return type_value(b, tt.mode_t(), span);
    if (name == "Sanitize") return type_value(b, tt.sanitize_t(), span);
    rep(b, "S012", name_span, $"builtin has no '{name}' (it has arch, libc, endian, os, mode, is_test, sanitize, profile and the types Src, Os, Mode, Sanitize)");
    return error_expr(b, span);
}

// 类型当值（只在编译期有：f.type == i32、交给 type 参数）
pub fn type_value(b: *Body, t: ?*Type, span: ast.Span) *hir.Expr {
    const ty = t ?? return error_expr(b, span);
    if (is_err(ty)) return error_expr(b, span);
    return mk(b, b.tt().meta_t, span, .{ .type_value = ty });
}

pub fn enum_member(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const et = t.data.enum_;
    const i = et.member_index(name);
    if (i == null) {
        rep(b, "S012", span, $"'{et.named.display}' has no member '{name}'");
        return error_expr(b, span);
    }
    deprecated_use(b.x.c, et.members.items[i].deprecated, name, b.at(span));
    member_use(b, .{ .begin = span.end - name.len as u32, .end = span.end }, t, name, false);
    return mk(b, t, span, .{ .int = et.members.items[i].value as i512 });
}

// Shape.none、.none：联合里没有载荷的变体
fn union_void(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const ut = t.data.union_;
    const i = ut.variant_index(name);
    if (i == null) {
        rep(b, "S012", span, $"'{ut.named.display}' has no variant '{name}'");
        return error_expr(b, span);
    }
    member_use(b, .{ .begin = span.end - name.len as u32, .end = span.end }, t, name, false);
    const pt = ut.variants.items[i].payload;
    if (pt.data != .void_) {
        rep(b, "S002", span, $"'.{name}' carries {tname(b, pt)}: write '{ut.named.display}{{ .{name} = … }}'");
        return error_expr(b, span);
    }
    return mk(b, t, span, .{ .union_init = .{ .variant = i as u32, .payload = null } });
}

fn index(b: *Body, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    var base = check(b, ix.base, null);
    if (is_err(base.ty)) return base;
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.data == .vector or e.named() != null) base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.data == .vector) return vector_index(b, base, n, ix); // v[i]、m[r, c]
    if (t.named() != null) return op_index(b, t, base, n, ix); // operator[]
    if (ix.more.len != 0) {
        rep(b, "S002", ix.more[0].span, $"only types with 'operator[]' take several indices");
        return error_expr(b, n.span);
    }
    const pre = new_block(b, n.span);
    const i = index_bound(b, ix.index, &base, pre);
    var checked = true;
    const elem_t: ?*Type = switch (t.data) {
        .array => |a| a.elem,
        .slice => |sl| sl.elem,
        .pointer => |pt| if (pt.many) pt.elem else null,
        .gpu_buffer => |g| g.elem,
        else => null,
    };
    if (t.data == .pointer or t.data == .gpu_buffer) checked = false; // GPU 上不做运行时检查（syntax.md 第 19.2 节）
    const elem = elem_t;
    if (elem == null) {
        rep(b, "S002", n.span, $"can't index {tname(b, t)} (only arrays, slices and [*]T)");
        return error_expr(b, n.span);
    }
    if (is_err(i.ty)) return error_expr(b, n.span);
    if (t.data == .array) { // 常量下标越界：编译期就报
        if (const_int(i)) |v| {
            if (v >= t.data.array.len as i512) {
                rep(b, "S007", ix.index.span, $"index {v} is out of bounds for {tname(b, t)}");
                return error_expr(b, n.span);
            }
        }
    }
    return with_pre(b, pre, mk(b, elem, n.span, .{ .index = .{ .base, .index = i, .checked } }), n.span);
}

// xs[lo..hi]：数组（要是位置）、切片、[*]T（要写 hi）
fn slice_expr(b: *Body, n: *ast.Node, se: ast.SliceExpr) *hir.Expr {
    var base = check(b, se.base, null);
    if (is_err(base.ty)) return base;
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.named() != null) base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.named() != null) return op_slice(b, t, base, n, se); // operator[..]
    const pre = new_block(b, n.span);
    const lo = index_bound(b, se.lo, &base, pre);
    const hi = if (se.hi) |h| index_bound(b, h, &base, pre) else null;
    const tt = b.tt();
    var result: *Type = undefined;
    switch (t.data) {
        .array => |a| {
            if (!is_place(base)) {
                rep(b, "S016", se.base.span, $"can't slice an array value; store it in a variable first");
                return error_expr(b, n.span);
            }
            if (hir.is_volatile(base)) return volatile_slice(b, n);
            result = tt.slice(a.elem, !is_mutable(base));
        },
        .slice => result = t,
        .pointer => |pt| {
            if (!pt.many) {
                rep(b, "S002", n.span, $"can't slice {tname(b, t)} (only arrays, slices and [*]T)");
                return error_expr(b, n.span);
            }
            if (hi == null) {
                rep(b, "S002", n.span, $"slicing a [*]T needs the end: 'p[lo..hi]' (its length isn't known)");
                return error_expr(b, n.span);
            }
            if (pt.is_volatile) return volatile_slice(b, n);
            result = tt.slice(pt.elem, pt.is_const);
        },
        else => {
            rep(b, "S002", n.span, $"can't slice {tname(b, t)} (only arrays, slices and [*]T)");
            return error_expr(b, n.span);
        },
    }
    if (is_err(lo.ty) or (hi != null and is_err(hi.!.ty))) return error_expr(b, n.span);
    return with_pre(b, pre, mk(b, result, n.span, .{ .slice = .{ .base, .lo, .hi } }), n.span);
}

// 切片不带 volatile（syntax.md 第 19.3 节）：切出来就丢了，不让切
fn volatile_slice(b: *Body, n: *ast.Node) *hir.Expr {
    rep(b, "S002", n.span, $"can't slice volatile memory (a slice isn't volatile); index the '[*]volatile T' instead");
    return error_expr(b, n.span);
}

// 下标：usize（有符号的要写 as）
pub fn usize_index(b: *Body, n: *ast.Node) *hir.Expr {
    const e = check(b, n, b.tt().usize_t());
    if (e.ty.is_int() and e.ty.data.int.is_signed) {
        rep(b, "S008", n.span, $"an index is unsigned (usize); convert {tname(b, e.ty)} with 'as'");
        return error_expr(b, n.span);
    }
    return coerce(b, e, b.tt().usize_t());
}

// 下标、切片的一头；^n 从末尾数：长度 - n（切片有副作用的先存进 pre 里的隐藏变量，只算一次）
fn index_bound(b: *Body, n: *ast.Node, base: **hir.Expr, pre: *hir.Block) *hir.Expr {
    if (n.data != .unary or n.data.unary.op != .caret) return usize_index(b, n);
    const k = usize_index(b, n.data.unary.operand);
    const t = base.*.ty;
    if (is_err(t) or is_err(k.ty)) return error_expr(b, n.span);
    const tt = b.tt();
    var len: *hir.Expr = undefined;
    switch (t.data) {
        .array => |a| len = mk(b, tt.usize_t(), n.span, .{ .int = a.len as i512 }),
        .slice => {
            if (!pure(base.*)) { // 有副作用的（调用）先存起来只算一次；名字、字段直接再读一遍长度（结果照旧是能赋值、能取地址的位置）
                const h = hidden_local(b, "__base", t, n.span);
                pre.stmts.push(b.al(), var_stmt(b, n.span, h, base.*)).!;
                base.* = local_ref(b, h, n.span);
            }
            len = mk(b, tt.usize_t(), n.span, .{ .len = base.* });
        },
        else => {
            rep(b, "S002", n.span, $"'^n' counts from the end, so it needs a length: it works on arrays and slices, not {tname(b, t)}");
            return error_expr(b, n.span);
        },
    }
    if (const_int(len)) |lv| { // 都是常量：编译期就算（数组的越界编译期报）
        if (const_int(k)) |kv| {
            if (kv > lv) {
                rep(b, "S007", n.span, $"'^{kv}' is before the start of {tname(b, t)}");
                return error_expr(b, n.span);
            }
            return mk(b, tt.usize_t(), n.span, .{ .int = lv - kv });
        }
    }
    return mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .sub, .lhs = len, .rhs = k } });
}

// pre 里有语句时套成语句表达式
pub fn with_pre(b: *Body, pre: *hir.Block, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (pre.stmts.items.len == 0) return e;
    return stmt_expr(b, e.ty, span, pre, e);
}

// ---------------------------------------------------------------- 字面量：结构体、联合、数组（syntax.md 第 5、7、8 节）

// .{ … }：要的类型定了它是什么；没有要的类型的是元组、编译器造的结构体
fn anon_init(b: *Body, n: *ast.Node, items: []ast.InitItem, expected: ?*Type) *hir.Expr {
    const t = expected ?? return anon_literal(b, n, items);
    if (is_err(t)) return error_expr(b, n.span);
    if (t.is_untyped()) return anon_literal(b, n, items);
    return init_value(b, n, t, items);
}

// T{ … } / [_]T{ … }
fn typed_init(b: *Body, n: *ast.Node, ti: ast.TypedInit) *hir.Expr {
    var t: *Type = undefined;
    if (ti.ty.data == .array_type and ti.ty.data.array_type.len.data == .ident and ti.ty.data.array_type.len.data.ident == "_") {
        const elem = resolve_type(b.ctx(), ti.ty.data.array_type.elem); // [_]T{ … }：长度是元素的个数
        t = if (is_err(elem)) elem else b.tt().array(elem, ti.items.len as u64);
    } else {
        t = resolve_type(b.ctx(), ti.ty);
    }
    if (is_err(t)) return error_expr(b, n.span);
    return init_value(b, n, t, ti.items);
}

fn init_value(b: *Body, n: *ast.Node, t: *Type, items: []ast.InitItem) *hir.Expr {
    const tt = b.tt();
    switch (t.data) {
        .union_ => |ut| {
            // Shape{ .circle = 2 }：一个变体和它的载荷
            if (items.len != 1 or items[0].name.len == 0) {
                rep(b, "S002", n.span, $"a union is initialized with one variant: '{ut.named.display}{{ .name = … }}'");
                return error_expr(b, n.span);
            }
            const it = items[0];
            const i = ut.variant_index(it.name);
            if (i == null) {
                rep(b, "S012", it.name_span, $"'{ut.named.display}' has no variant '{it.name}'");
                return error_expr(b, n.span);
            }
            member_use(b, it.name_span, t, it.name, false);
            const pt = ut.variants.items[i].payload;
            if (pt.data == .void_) {
                rep(b, "S002", it.name_span, $"'.{it.name}' carries no value; write '.{it.name}'");
                const text = n_text(b, n.span);
                if (text.index_of("{")) |brace| { // Shape{ .none = {} } → Shape.none、.{ .none = {} } → .none
                    const head = text[0..brace].trim();
                    const with = fmt.alloc_print(b.al(), $"{if (head.len == 0 or head == ".") "" else head}.{it.name}").!;
                    fix(b, fmt.alloc_print(b.al(), $"write '{with}'").!, n.span, with);
                }
                return error_expr(b, n.span);
            }
            const v = it.value;
            return mk(b, t, n.span, .{ .union_init = .{ .variant = i as u32, .payload = expr(b, v, pt) } });
        },
        .optional => |elem| { // 期望 ?T / E!T：按 T 查再包上
            if (elem.data == .pointer) {
                rep(b, "S002", n.span, $"'.{{ … }}' is a value, and {tname(b, t)} wants a pointer: write '&.{{ … }}' (a temporary) or point at a variable");
                return error_expr(b, n.span);
            }
            return coerce(b, init_value(b, n, elem, items), t);
        },
        .error_union => |eu| return coerce(b, init_value(b, n, eu.payload, items), t),
        .struct_ => |si| {
            if (si.shape == .tuple) return tuple_init(b, n, t, si, items);
            return struct_init(b, n, t, si, items);
        },
        .array => |arr| {
            var elems: List(*hir.Expr) = .{};
            for it in items {
                if (it.name.len != 0 or it.spread) {
                    rep(b, "S002", it.name_span, $"an array is initialized by position: '.{{ 1, 2, 3 }}'");
                    return error_expr(b, n.span);
                }
                const v = it.value;
                elems.push(b.al(), expr(b, v, arr.elem)).!;
            }
            if (elems.items.len != arr.len) {
                rep(b, "S002", n.span, $"{tname(b, t)} needs {arr.len} elements, got {elems.items.len}");
                return error_expr(b, n.span);
            }
            return mk(b, t, n.span, .{ .array_init = elems.to_owned_slice(b.al()).! });
        },
        .vector => |v| { // 向量、矩阵按列主序写（一列一列，和内存里的样子一样）
            const elems = mem.alloc(b.al(), *hir.Expr, items.len).!;
            for it, i in items, [0..) {
                if (it.name.len != 0 or it.spread) {
                    rep(b, "S002", it.name_span, $"a vector is initialized by position: '.{{ 1, 2, 3 }}'");
                    return error_expr(b, n.span);
                }
                elems[i] = expr(b, it.value, v.elem);
            }
            if (elems.len != v.len) {
                rep(b, "S002", n.span, $"{tname(b, t)} needs {v.len} elements, got {elems.len}");
                return error_expr(b, n.span);
            }
            return mk(b, t, n.span, .{ .array_init = elems });
        },
        .enum_ => {
            if (flags_enum(t)) return flags_value(b, t, items, n.span);
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}");
            return error_expr(b, n.span);
        },
        else => {
            _ = tt;
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}");
            return error_expr(b, n.span);
        },
    }
}

pub fn struct_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items0: []ast.InitItem) *hir.Expr {
    const nd = t.named().!;
    const items = shorthand(b, items0);
    const fields = mem.alloc(b.al(), ?*hir.Expr, si.fields.items.len).!;
    for *f in fields { f.* = null; }
    const pre = new_block(b, n.span);
    var base: ?*hir.Expr = null; // ..x：没写的字段照它的（它先算，存进隐藏变量）
    var const_base: ?[]*hir.Expr = null; // x 是常量结构体：直接拿它的字段（全局变量的初值要合成一个常量）
    var had_spread = false;
    for it, k in items, [0..) {
        if (it.spread) {
            had_spread = true;
            if (k != 0) rep(b, "S002", it.name_span, $"'..x' goes first in the literal");
            const v = check(b, it.value, null);
            if (is_err(v.ty)) continue;
            if (v.ty != t) {
                rep(b, "S002", it.value.span, $"'..x' must be the same type as the literal ({tname(b, t)}), found {tname(b, v.ty)}");
                continue;
            }
            const known = ct_known(v);
            if (known.data == .struct_init and is_constant(known)) const_base = known.data.struct_init;
            if (base == null and const_base == null) base = hoist(b, v, pre, "__base");
            continue;
        }
        const value = it.value;
        if (it.name.len == 0) {
            rep(b, "S002", value.span, $"'{nd.display}' is initialized by field name: '.{{ .x = … }}'");
            return error_expr(b, n.span);
        }
        const i = si.field_index(it.name);
        if (i == null) {
            rep(b, "S012", it.name_span, $"'{nd.display}' has no field '{it.name}'");
            continue;
        }
        member_use(b, it.name_span, t, it.name, value.data == .ident and value.span.begin == it.name_span.begin);
        if (fields[i] != null) {
            rep(b, "S003", it.name_span, $"field '{it.name}' is initialized twice");
            continue;
        }
        var ft = si.fields.items[i].ty;
        if (t == b.tt().struct_field_t() and i == 2) { // #StructField 的 .default：.type 检查时就知道的话按它查
            if (fields[1]) |f1| {
                if (f1.data == .type_value) ft = f1.data.type_value;
            }
        }
        fields[i] = expr(b, value, ft);
    }
    var out: List(*hir.Expr) = .{};
    const decl_fields: []ast.FieldDecl = if (nd.decl) |d| d.data.container_type.fields else &.{};
    for f, i in fields, [0..) {
        if (f) |v| {
            out.push(b.al(), v).!;
            continue;
        }
        if (const_base) |cb| {
            if (i < cb.len) {
                out.push(b.al(), cb[i]).!;
                continue;
            }
        }
        if (base) |x| {
            if (si.backing != null) {
                out.push(b.al(), from_bits(b, to_bits(b, x, bits_type(b, t)), si.fields.items[i].ty, si.bit_offset.items[i], n.span)).!;
            } else {
                out.push(b.al(), mk(b, si.fields.items[i].ty, n.span, .{ .field = .{ .base = x, .index = i as u32 } })).!;
            }
            continue;
        }
        if (si.fields.items[i].default) |d| {
            out.push(b.al(), d).!;
            continue;
        }
        if (i < decl_fields.len and decl_fields[i].value != null) { // 写了默认值、解析字段时报过错：不再连着报
            out.push(b.al(), error_expr(b, n.span)).!;
            continue;
        }
        if (!had_spread) rep(b, "S002", n.span, $"missing field '{si.fields.items[i].name}' of '{nd.display}'");
        out.push(b.al(), error_expr(b, n.span)).!;
    }
    if (si.backing != null) return with_pre(b, pre, packed_value(b, t, out.items, n.span), n.span); // packed struct：一个整数
    return with_pre(b, pre, mk(b, t, n.span, .{ .struct_init = out.to_owned_slice(b.al()).! }), n.span);
}

// .{ .x }：字段同名的简写（语法上是枚举字面量的元组）换成 .{ .x = x }
fn shorthand(b: *Body, items: []ast.InitItem) []ast.InitItem {
    const out = mem.dupe(b.al(), ast.InitItem, items).!;
    for *it in out {
        if (it.name.len != 0 or it.spread) continue;
        const v = it.value;
        if (v.data != .enum_lit) continue;
        const name = v.data.enum_lit;
        const span = ast.Span{ .begin = v.span.end - (name.len as u32), .end = v.span.end };
        const id = mem.create(b.al(), ast.Node).!;
        id.* = .{ .span, .data = .{ .ident = name } };
        it.* = .{ .name, .name_span = span, .value = id };
    }
    return out;
}

// 不是位置（调了函数这些）的值先存进 pre 里的隐藏变量：只算一次
pub fn hoist(b: *Body, e: *hir.Expr, pre: *hir.Block, name: []const u8) *hir.Expr {
    if (e.data == .local or e.data == .global or is_constant(e)) return e;
    const h = hidden_local(b, name, e.ty, n_span(b, e));
    pre.stmts.push(b.al(), var_stmt(b, n_span(b, e), h, e)).!;
    return local_ref(b, h, n_span(b, e));
}

// 表达式的位置（字节范围；模块是这个函数的）
pub fn n_span(b: *Body, e: *hir.Expr) ast.Span {
    _ = b;
    return .{ .begin = e.span.begin, .end = e.span.end };
}

// 元组：按位置，个数要对上，元素按它的类型查
fn tuple_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items: []ast.InitItem) *hir.Expr {
    for it in items {
        if (it.name.len != 0 or it.spread) {
            rep(b, "S002", it.name_span, $"a tuple is initialized by position: '.{{ a, b }}'");
            return error_expr(b, n.span);
        }
    }
    if (items.len != si.fields.items.len) {
        rep(b, "S002", n.span, $"{tname(b, t)} has {si.fields.items.len} elements, the literal has {items.len}");
        return error_expr(b, n.span);
    }
    const elems = mem.alloc(b.al(), *hir.Expr, items.len).!;
    for it, i in items, [0..) { elems[i] = expr(b, it.value, si.fields.items[i].ty); }
    return mk(b, t, n.span, .{ .struct_init = elems });
}

// 没有期望的类型时的 .{ … }：都按位置是元组，都带名字（和空的 .{}）是编译器造的结构体；元素要自己有类型
fn anon_literal(b: *Body, n: *ast.Node, items0: []ast.InitItem) *hir.Expr {
    const items = shorthand(b, items0); // .{ .n, .id }：没有期望的类型时，单独的 .名字 不会是枚举字面量（它没有类型）
    const named = items.len == 0 or items[0].name.len != 0;
    var tys: List(*Type) = .{};
    var names: List([]const u8) = .{};
    var vals: List(*hir.Expr) = .{};
    var bad = false;
    for it in items {
        if (it.spread) {
            rep(b, "S006", it.name_span, $"'..x' needs the literal's type: write 'T{{ ..x, … }}' or give the variable a type");
            bad = true;
            continue;
        }
        const value = it.value;
        if ((it.name.len == 0) == named) {
            rep(b, "S002", value.span, $"a struct literal names every field (or none: a tuple)");
            bad = true;
            continue;
        }
        if (named) {
            var dup = false;
            for x in names.items { dup = dup or x == it.name; }
            if (dup) {
                rep(b, "S003", it.name_span, $"field '{it.name}' is given twice");
                bad = true;
                continue;
            }
        }
        const v = expr(b, value, null);
        if (is_err(v.ty)) {
            bad = true;
            continue;
        }
        if (v.ty.is_untyped() or v.ty.data == .void_ or v.ty.data == .noreturn) {
            const what = if (named) "give the field a type" else "give the tuple element a type";
            if (v.ty.is_untyped()) {
                const as_t = if (v.ty.data == .untyped_float) "f64" else "i32";
                rep(b, "S006", value.span, $"{what}: write '{n_text(b, value.span)} as {as_t}'");
            } else {
                rep(b, "S006", value.span, $"{what}");
            }
            bad = true;
            continue;
        }
        tys.push(b.al(), v.ty).!;
        names.push(b.al(), it.name).!;
        vals.push(b.al(), v).!;
    }
    if (bad) return error_expr(b, n.span);
    const elem_tys = tys.to_owned_slice(b.al()).!;
    const t = if (named) b.tt().anon_struct(names.to_owned_slice(b.al()).!, elem_tys) else b.tt().tuple(elem_tys);
    return mk(b, t, n.span, .{ .struct_init = vals.to_owned_slice(b.al()).! });
}

// ---------------------------------------------------------------- 可选和错误（syntax.md 第 9、10 节）

// 编译器自己加的局部变量（存一次的值）：不进作用域、不进调试信息
pub fn hidden_local(b: *Body, name: []const u8, ty: *Type, span: ast.Span) *hir.Local {
    const l = mem.create(b.al(), hir.Local).!;
    l.* = .{ .name, .ty, .span = b.at(span), .hidden = true };
    return l;
}

pub fn local_ref(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    return mk(b, l.ty, span, .{ .local = l });
}

// 先跑一段语句再取值
pub fn stmt_expr(b: *Body, ty: *Type, span: ast.Span, body: *hir.Block, value: ?*hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .stmt_expr = .{ .body, .value } });
}

pub fn var_stmt(b: *Body, span: ast.Span, l: *hir.Local, init: ?*hir.Expr) *hir.Stmt {
    return st(b, span, .{ .var_ = .{ .local = l, .init } });
}

// x.?：取可选的值，没有值就停（debug 档查）
// 要的是可空值本身：这个名字即使判过空也不缩小
pub fn check_optional(b: *Body, n: *ast.Node) *hir.Expr {
    if (n.data != .ident) return check(b, n, null);
    const outer = b.keep_optional;
    b.keep_optional = true;
    const r = check(b, n, null);
    b.keep_optional = outer;
    return r;
}

fn unwrap(b: *Body, n: *ast.Node, base: *ast.Node) *hir.Expr {
    const o = check_optional(b, base);
    if (o.ty.data != .optional) {
        if (!is_err(o.ty)) rep(b, "S002", n.span, $"'.?' needs an optional, found {tname(b, o.ty)}");
        return error_expr(b, n.span);
    }
    return mk(b, o.ty.data.optional, n.span, .{ .opt_value = .{ .opt = o } });
}

// x.!：取 E!T 的值，出错就停（所有档都查，先打错误返回追踪）
// x.!：E!T 取值，出错就停（所有档都查，先打错误返回追踪）；?T 取值，没有值就停
fn unwrap_error(b: *Body, n: *ast.Node, base: *ast.Node) *hir.Expr {
    const a = check_optional(b, base);
    if (a.ty.data == .optional) return mk(b, a.ty.data.optional, n.span, .{ .opt_value = .{ .opt = a } }); // 同 .?：可当左值，两档都查
    if (a.ty.data != .error_union) {
        if (!is_err(a.ty)) rep(b, "S002", n.span, $"'.!' needs an error union or an optional, found {tname(b, a.ty)}");
        return error_expr(b, n.span);
    }
    const eu = a.ty.data.error_union;
    const tt = b.tt();
    const tmp = hidden_local(b, "__res", a.ty, base.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, base.span, tmp, a)).!;
    const code = mk(b, eu.set, n.span, .{ .err_code = local_ref(b, tmp, base.span) });
    const name = mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .error_name = code });
    var args: List(*hir.Expr) = .{};
    args.push(b.al(), name).!;
    const stop = mk(b, tt.noreturn_t, n.span, .{ .intrinsic = .{ .op = .panic_error, .args = args.to_owned_slice(b.al()).! } });
    const is_e = mk(b, tt.bool_t, n.span, .{ .err_is_err = local_ref(b, tmp, base.span) });
    pre.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = is_e, .then = st(b, n.span, .{ .expr = stop }), .otherwise = null } })).!;
    if (eu.payload.data == .void_) return stmt_expr(b, tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    return stmt_expr(b, eu.payload, n.span, pre, mk(b, eu.payload, n.span, .{ .err_value = local_ref(b, tmp, base.span) }));
}

fn body_ret(b: *Body) *Type {
    return fn_body_ret(b.func.!);
}

fn is_fn_box(n: *const ast.Node) bool {
    return n.data == .builtin_call and n.data.builtin_call.name == "fn_box";
}

// x orelse y / x catch y 的结果类型：一般是 x 的值的类型；x 是 []T、y 是 []const T 时是 []const T
fn peer_slice(b: *Body, payload: *Type, rhs: *hir.Expr) *Type {
    if (payload.data != .slice or rhs.ty.data != .slice) return payload;
    const ps = payload.data.slice;
    const rs = rhs.ty.data.slice;
    if (!ps.is_const and rs.is_const and rs.elem == ps.elem) return b.tt().slice_z(ps.elem, true, ps.zero_end and rs.zero_end);
    return payload;
}

// 根据类型和空值身份对应标签。子集会重新编号，不能按原联合的编号读取新联合。
fn result_index(to: *Type, payload: *Type, absent: bool) ?u32 {
    for v, i in to.data.union_.variants.items, [0..) {
        if (v.payload == payload and (v.name == "null") == absent) return i as u32;
    }
    return null;
}

pub fn tag_matches(b: *Body, value: *hir.Expr, i: usize) *hir.Expr {
    const tag = value.ty.data.union_.tag.!;
    const lhs = mk_at(b, tag, value.span, .{ .tag_of = value });
    const rhs = mk_at(b, tag, value.span, .{ .int = i as i512 });
    return mk_at(b, b.tt().bool_t, value.span, .{ .compare = .{ .op = .eq, .lhs, .rhs } });
}

// value 已经存入临时变量。只在选中的一侧读取载荷，范围由调用方的分支条件保证。
fn select_result(b: *Body, value: *hir.Expr, to: *Type, errors: ?bool) ?*hir.Expr {
    var result: ?*hir.Expr = null;
    for v, i in value.ty.data.union_.variants.items, [0..) {
        if (errors != null) {
            if ((v.payload.error_base != null) != errors) continue;
        }
        const payload = if (v.payload.data == .void_) mk_at(b, v.payload, value.span, .undef)
            else mk_at(b, v.payload, value.span, .{ .payload = .{ .base = value, .variant = i as u32, .checked = false } });
        if (to == v.payload and v.name != "null") return payload;
        if (to.data != .union_ or !to.data.union_.choice) return null;
        const mapped = result_index(to, v.payload, v.name == "null") ?? return null;
        const one = mk_at(b, to, value.span, .{ .union_init = .{ .variant = mapped, .payload = if (v.payload.data == .void_) null else payload } });
        if (result) |prev| {
            result = mk_at(b, to, value.span, .{ .if_expr = .{ .cond = tag_matches(b, value, i), .then = one, .otherwise = prev } });
        } else result = one;
    }
    return result;
}

// 转交一个子联合时，所有来源分支都必须在目的类型中精确存在。先求值一次，再逐项重建。
fn widen_choice(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const at = ast.Span{ .begin = e.span.begin, .end = e.span.end };
    const tmp = hidden_local(b, "__forward", e.ty, at);
    const result = select_result(b, local_ref(b, tmp, at), to, null) ?? return mismatch(b, e, to);
    const pre = new_block(b, at);
    pre.stmts.push(b.al(), var_stmt(b, at, tmp, e)).!;
    return stmt_expr(b, to, at, pre, result);
}

const CatchParts = struct { failed: *hir.Expr, failure: *hir.Expr, success: *hir.Expr };

// ref 必须是已求值的局部值。catch 和自动追踪按同一组错误标签判断。
pub fn failure_test(b: *Body, ref: *hir.Expr) *hir.Expr {
    const tt = b.tt();
    if (ref.ty.data == .error_union) return mk_at(b, tt.bool_t, ref.span, .{ .err_is_err = ref });
    if (ref.ty.error_base != null) return mk_at(b, tt.bool_t, ref.span, .{ .bool_ = true });
    var failed: ?*hir.Expr = null;
    for v, i in ref.ty.data.union_.variants.items, [0..) {
        if (v.payload.error_base == null) continue;
        const test = tag_matches(b, ref, i);
        failed = if (failed) |prev| mk_at(b, tt.bool_t, ref.span, .{ .logical = .{ .is_and = false, .lhs = prev, .rhs = test } }) else test;
    }
    return failed.!;
}

fn catch_parts(b: *Body, ref: *hir.Expr) ?CatchParts {
    const tt = b.tt();
    if (ref.ty.data == .error_union) {
        const eu = ref.ty.data.error_union;
        return .{
            .failed = failure_test(b, ref),
            .failure = mk_at(b, eu.set, ref.span, .{ .err_code = ref }),
            .success = mk_at(b, eu.payload, ref.span, if (eu.payload.data == .void_) .undef else .{ .err_value = ref }),
        };
    }
    if (ref.ty.data != .union_ or !ref.ty.data.union_.choice) return null;
    // 原联合已经按稳定类型键排序。两个子集各自保持原顺序，null 始终属于成功侧。
    const variants = ref.ty.data.union_.variants.items;
    const scratch = mem.alloc(b.al(), *Type, variants.len).!;
    var ns: usize = 0;
    var ne: usize = 0;
    var nullable = false;
    for v in variants {
        if (v.payload.error_base != null) {
            ne += 1;
        } else if (v.name == "null") {
            nullable = true;
        } else {
            scratch[ns] = v.payload;
            ns += 1;
        }
    }
    if (ne == 0 or (ns == 0 and !nullable)) {
        mem.free(b.al(), scratch);
        return null;
    }
    const success = if (ns == 1 and !nullable) scratch[0] else tt.choice(scratch[0..ns], nullable);
    var i = ns;
    for v in variants {
        if (v.payload.error_base != null) {
            scratch[i] = v.payload;
            i += 1;
        }
    }
    const failure = if (ne == 1) scratch[ns] else tt.choice(scratch[ns..i], false);
    mem.free(b.al(), scratch);
    return .{ .failed = failure_test(b, ref), .failure = select_result(b, ref, failure, true).!, .success = select_result(b, ref, success, false).! };
}

// e catch b / e catch |err| b
// try x 就是 x catch |err| return err：错误返回追踪、errdefer 照显式的写法
fn try_expr(b: *Body, n: *ast.Node, value: *ast.Node, expected: ?*Type) *hir.Expr {
    if (b.defer_depth > 0) {
        rep(b, "S013", n.span, $"'try' can't leave a 'defer' block; handle the error with 'catch'");
        shadow_expr(b, value);
        return error_expr(b, n.span);
    }
    if (b.func != null and b.paste == null) { // 贴进来的函数体里，return 出的是那段体
        const f = b.func.!;
        const ret = fn_body_ret(f);
        if (ret.data != .error_union and !ret.has_error_branch()) {
            rep(b, "S002", n.span, $"'try' passes the error to the caller, but '{f.display}' can't return one; handle it with 'catch'");
            shadow_expr(b, value);
            return error_expr(b, n.span);
        }
    }
    const al = b.al();
    const name = "__try_err"; // 源码里写不出来的名字不会撞
    const used = mem.create(al, ast.Node).!;
    used.* = .{ .span = n.span, .data = .{ .ident = name } };
    const ret = mem.create(al, ast.Node).!;
    ret.* = .{ .span = n.span, .data = .{ .return_expr = used } };
    const cap = mem.create(al, ast.Capture).!;
    cap.* = .{ .name, .span = n.span };
    return catch_expr(b, n, .{ .lhs = value, .rhs = ret, .capture = cap, .op_span = n.span }, expected);
}

fn catch_expr(b: *Body, n: *ast.Node, c: ast.Catch, expected: ?*Type) *hir.Expr {
    b.runtime_depth += 1;
    const tt = b.tt();
    const a = check(b, c.lhs, if (is_fn_box(c.lhs)) expected else null);
    const tmp = hidden_local(b, "__res", a.ty, c.lhs.span);
    const parts = catch_parts(b, local_ref(b, tmp, c.lhs.span));
    if (parts == null) {
        if (!is_err(a.ty)) {
            const hint = if (a.ty.data == .optional) ": use 'orelse' to handle null" else if (a.ty.data == .union_ and a.ty.data.union_.choice) ": use 'switch' or 'if ... is ...' to handle the alternatives" else "";
            rep(b, "S002", c.op_span, $"'catch' needs an error union on the left, found {tname(b, a.ty)}{hint}");
        }
        shadow_expr(b, c.rhs); // LSP：左边不对（占位的类型）右边也试查，里面的名字要着色、能跳
        const outcome: *hir.Expr = error_expr(b, n.span);
        b.runtime_depth -= 1;
        return outcome;
    }
    const payload = parts.success.ty;
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, c.lhs.span, tmp, a)).!;
    // 显式返回的失败支没有合流值。照语句检查捕获和 return，成功支只读一次临时结果。
    const exits = c.rhs.data == .return_expr or c.rhs.data == .throw_expr;
    const hint: hir.Hint = if (exits and c.capture != null) .unlikely else branch_hint(b, c.rhs);
    if (payload.data == .void_ or exits or c.rhs.data == .block) {
        b.catch_depth += 1;
        const eb = if (c.capture) |cap| st(b, c.rhs.span, .{ .block = capture_body(b, c.rhs, cap, parts.failure) }) else branch(b, c.rhs);
        b.catch_depth -= 1;
        if (payload.data != .void_ and !diverges(eb)) {
            rep(b, "S002", c.rhs.span, $"a branch used as a value must provide an expression or leave with return, break or continue");
        }
        pre.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = hinted(b, parts.failed, hint, .none, c.op_span), .then = eb, .otherwise = null } })).!;
        const value = parts.success;
        const outcome: *hir.Expr = stmt_expr(b, payload, n.span, pre, value);
        b.runtime_depth -= 1;
        return outcome;
    }
    b.push_scope();
    const eb = new_block(b, c.rhs.span);
    if (c.capture) |cap| bind_capture(b, cap, parts.failure, eb);
    // x catch null、要的是 ?T 的地方：结果是 ?T
    const want_opt = expected != null and expected.!.data == .optional and expected.!.data.optional == payload;
    const to_opt = a.ty.data == .error_union and payload.data != .optional and (c.rhs.data == .null_lit or want_opt);
    b.catch_depth += 1;
    const bv = check(b, c.rhs, if (to_opt) tt.optional(payload) else payload);
    b.catch_depth -= 1;
    const res_t = if (to_opt) tt.optional(payload) else peer_slice(b, payload, bv);
    var r = coerce(b, bv, res_t);
    b.pop_scope();
    if (eb.stmts.items.len != 0) r = mk_at(b, r.ty, r.span, .{ .stmt_expr = .{ .body = eb, .value = r } });
    const val = coerce(b, parts.success, res_t);
    const res = mk(b, res_t, n.span, .{ .if_expr = .{ .cond = hinted(b, parts.failed, hint, .none, c.op_span), .then = r, .otherwise = val } });
    const outcome: *hir.Expr = stmt_expr(b, res_t, n.span, pre, res);
    b.runtime_depth -= 1;
    return outcome;
}

// a orelse b：a 没有值时是 b（b 可以是 return / continue 这类走不到后面的，也可以是同样的 ?T）；a 只算一次
fn orelse_expr(b: *Body, n: *ast.Node, bin: ast.Binary) *hir.Expr {
    b.runtime_depth += 1;
    const tt = b.tt();
    const a = check_optional(b, bin.lhs);
    if (a.ty.data != .optional) {
        if (!is_err(a.ty)) {
            const hint = if (a.ty.data == .error_union) ": handle the error first with 'catch'" else "";
            rep(b, "S002", bin.op_span, $"'orelse' needs an optional on the left, found {tname(b, a.ty)}{hint}");
        }
        shadow_expr(b, bin.rhs);
        const outcome: *hir.Expr = error_expr(b, n.span);
        b.runtime_depth -= 1;
        return outcome;
    }
    const ot = a.ty;
    const tmp = hidden_local(b, "__opt", ot, bin.lhs.span);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, tmp, a)).!;
    const hint = branch_hint(b, bin.rhs); // orelse 的块第一句的 #branch_hint：没有值那边
    var y = check(b, bin.rhs, ot.data.optional);
    const has = hinted(b, mk(b, tt.bool_t, n.span, .{ .opt_has = local_ref(b, tmp, bin.lhs.span) }), .none, hint, bin.op_span);
    var res: *hir.Expr = undefined;
    if (y.ty == ot) {
        res = mk(b, ot, n.span, .{ .if_expr = .{ .cond = has, .then = local_ref(b, tmp, bin.lhs.span), .otherwise = y } });
    } else {
        const res_t = peer_slice(b, ot.data.optional, y);
        y = coerce(b, y, res_t);
        const v = coerce(b, mk(b, ot.data.optional, n.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, bin.lhs.span), .checked = false } }), res_t);
        res = mk(b, res_t, n.span, .{ .if_expr = .{ .cond = has, .then = v, .otherwise = y } });
    }
    const outcome: *hir.Expr = stmt_expr(b, res.ty, n.span, pre, res);
    b.runtime_depth -= 1;
    return outcome;
}

// error.x 先按上下文匹配标记的枚举，保持枚举身份。只有旧错误集使用全局错误编号。
fn error_lit(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    if (expected != null) {
        if (expected.has_error_branch()) {
            if (probing(b.x.c, name)) probe_errors(b.x.c, expected);
            const selected = expected.error_member(name);
            if (selected == .ambiguous) {
                rep(b, "S002", n.span, $"ambiguous error.{name} in {tname(b, expected)}; qualify the enum member or use 'as !Enum'");
                return error_expr(b, n.span);
            }
            if (selected == .found) return enum_member(b, selected.found, name, n.span);
            rep(b, "S012", n.span, $"no error alternative of {tname(b, expected)} declares '{name}'");
            return error_expr(b, n.span);
        }
        if (expected.data == .enum_ or (expected.data == .union_ and expected.data.union_.choice)) {
            rep(b, "S002", n.span, $"'error.{name}' requires an error enum in {tname(b, expected)}; mark the error alternative with '!' or write 'EnumName.{name}'");
            return error_expr(b, n.span);
        }
    }
    b.x.c.w.note_error(name);
    if (b.x.c.w.opts.index != null) index_builtin(b.x.c, .{ .unit = b.x.c.unit, .begin = n.span.end - name.len as u32, .end = n.span.end }, fmt.alloc_print(b.al(), $"error.{name}").!, .enum_member, b.x.c.w.error_decls.get(name) ?? .{});
    if (!b.x.c.w.named_errors.put(b.al(), name).!) check_name(b.x.c, name, b.at(n.span), "error", false);
    return mk(b, b.tt().error_literal(name), n.span, .{ .error_const = name });
}

// return / break / continue / unreachable 当表达式（x orelse return null、catch break）：值是 noreturn
fn diverging(b: *Body, n: *ast.Node) *hir.Expr {
    const tt = b.tt();
    const blk = new_block(b, n.span);
    if (stmt(b, n)) |s| blk.stmts.push(b.al(), s).!;
    return stmt_expr(b, tt.noreturn_t, n.span, blk, mk(b, tt.noreturn_t, n.span, .undef));
}

// catch 和 orelse 等分支用作表达式时，语句体必须在产生值之前退出。
fn branch_exit(b: *Body, n: *ast.Node, blk: ast.Block) *hir.Expr {
    const body = block(b, n, blk.stmts);
    const whole = hir.Stmt{ .span = b.at(n.span), .data = .{ .block = body } };
    if (diverges(&whole)) return stmt_expr(b, b.tt().noreturn_t, n.span, body, mk(b, b.tt().noreturn_t, n.span, .undef));
    rep(b, "S002", n.span, $"a branch used as a value must provide an expression or leave with return, break or continue");
    return error_expr(b, n.span);
}

// ---------------------------------------------------------------- 落地和统一

// 错误集 → 装得下它的错误集
fn error_set_to(b: *Body, e: *hir.Expr, to: *Type, ts: *types.ErrorSetInfo) *hir.Expr {
    const fs = e.ty.data.error_set;
    // 过渡期：任意错误（!T 的错误）可以交给写了具体错误集的地方；旧错误集删掉时一起去掉
    if (fs.any or fs.subset_of(ts)) return cast_to(b, e, to, .error_set);
    var missing: List(u8) = .{};
    var n: u32 = 0;
    if (fs.any) {
        missing.append_slice(b.al(), "any error").!;
        n = 1;
    } else {
        for name in fs.names {
            if (ts.has(name)) continue;
            if (n != 0) missing.append_slice(b.al(), ", ").!;
            missing.append_slice(b.al(), "error.").!;
            missing.append_slice(b.al(), name).!;
            n += 1;
        }
    }
    const verb = if (n == 1) "is" else "are";
    b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"{missing.items} {verb} not in {tname(b, to)}").!);
    const exit_value: *hir.Expr = mk_at(b, b.tt().error_t, e.span, .undef);
    missing.deinit(b.al());
    return exit_value;
}

// 不丢信息的整数加宽：同符号变宽；无符号到更宽的有符号
pub fn int_widens(from: *Type, to: *Type) bool {
    const f = from.data.int;
    const t = to.data.int;
    if (f.is_signed == t.is_signed) return t.bits >= f.bits;
    return !f.is_signed and t.is_signed and t.bits > f.bits;
}

// 整数能不能不丢精度地变成这种浮点（有效位数）
fn int_fits_float(from: *Type, to: *Type) bool {
    const f = from.data.int;
    return (if (f.is_signed) f.bits - 1 else f.bits) <= to.data.float.precision();
}

// 没定类型的常量落到浮点类型上：精确值按它的格式舍入一次（就近、一样近取偶，math.RatBig.to_float_bits）；
// 舍入成无穷（f16 最大 65504）报 S007。f80 / f128 的值 f64 装不下时记位模式（float_bits）
fn land_rat(b: *Body, e: *hir.Expr, to: *Type, r: math.RatBig) *hir.Expr {
    const k = to.data.float;
    const bits = r.to_float_bits(k.format());
    const v = types.float_from_bits(bits, k);
    if (v != null and v.! - v.! != 0) { // 无穷
        const p = k.precision() as i32;
        const emax: i32 = (1 << ((k.exponent_bits() - 1) as u5)) - 1;
        const largest = if (k.fits_f64()) (2.0 - types.pow2(1 - p)) * types.pow2(emax) else 0;
        const hint = if (largest > 0) fmt.alloc_print(b.al(), $" (its largest value is {largest})").! else "";
        b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant doesn't fit in {tname(b, to)}{hint}").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (v != null) return mk_at(b, to, e.span, .{ .float = v });
    return mk_at(b, to, e.span, .{ .float_bits = bits });
}

fn mismatch(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const from = e.ty;
    const hint = if (from.is_int() and to.is_int()) " (narrowing or changing the sign needs 'as')" else if (from.is_numeric() and to.is_numeric()) " (convert with 'as')" else "";
    const ns = tname_pair(b, to, from);
    b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"expected {ns[0]}, found {ns[1]}{hint}").!);
    return mk_at(b, b.tt().error_t, e.span, .undef);
}

fn cast_to(b: *Body, e: *hir.Expr, to: *Type, kind: hir.CastKind) *hir.Expr {
    return mk_at(b, to, e.span, .{ .cast = .{ .kind, .value = e } });
}

// 隐式的转换（syntax.md 第 2.2 节）：不丢信息的才行；不行时报 S002 / S007
// f80 和 f128 互转调 compiler-rt 的 __extendxftf2 / __trunctfxf2：long double 不是 x87 的目标（安卓 x86_64，NDK 的 compiler-rt）没有，报错
fn float_resize_ok(b: *Body, from: *Type, to: *Type, at: Span) bool {
    const t = b.x.c.w.opts.target;
    if (!t.is_x86() or t.x87_long_double()) return true;
    const f = types.scalar_of(from).data.float;
    const g = types.scalar_of(to).data.float;
    if (!((f == .f80 and g == .f128) or (f == .f128 and g == .f80))) return true;
    b.x.c.err("S002", at, fmt.alloc_print(b.al(), $"converting between f80 and f128 calls compiler-rt's __extendxftf2 / __trunctfxf2, which {t.name()} doesn't have (its long double is binary128, not x87's); convert through f64").!);
    return false;
}

fn enum_view(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    if (e.data == .int) return mk_at(b, to, e.span, e.data);
    return cast_to(b, e, to, .reinterpret);
}

pub fn coerce(b: *Body, e: *hir.Expr, to0: ?*Type) *hir.Expr {
    const to = to0 ?? return e;
    const from = e.ty;
    if (from == to or is_err(to) or is_err(from) or to.data == .anyval or from.data == .noreturn) return e;
    if (to.error_base == from) return enum_view(b, e, to);
    if (to.data == .union_ and to.data.union_.choice) {
        if (from.data == .union_ and from.data.union_.choice) return widen_choice(b, e, to);
        var match: ?u32 = null;
        var marked: ?u32 = null;
        for v, i in to.data.union_.variants.items, [0..) {
            if (v.name == "null" or v.payload.data == .void_) continue;
            if (v.payload.error_base == from) marked = i as u32;
            if (v.payload != from and !(from.data == .untyped_int and v.payload.is_int()) and !(from.data == .untyped_float and v.payload.is_float())) continue;
            if (match != null) {
                b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"multiple alternatives of {tname(b, to)} accept this literal; use 'as' to select its type").!);
                return mk_at(b, b.tt().error_t, e.span, .undef);
            }
            match = i as u32;
        }
        const which = match ?? marked ?? return mismatch(b, e, to);
        const payload = coerce(b, e, to.data.union_.variants.items[which].payload);
        if (is_err(payload.ty)) return payload;
        return mk_at(b, to, e.span, .{ .union_init = .{ .variant = which, .payload } });
    }
    if ((from.distinct_name != null or to.distinct_name != null) and !from.is_untyped()) {
        const ns = tname_pair(b, to, from);
        b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"expected {ns[0]}, found {ns[1]}: a distinct type doesn't mix with others (convert with 'as')").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (to.is_decimal()) { // 十进制：字面量精确落地、窄的十进制、装得下的整数（sema/decimals.bsl）
        if (to_decimal(b, e, to)) |r| return r;
    }
    if (to.is_fixed()) { // 定点：只有字面量（舍入到最近的一格，sema/fixed_point.bsl）
        if (to_fixed(b, e, to)) |r| return r;
    }
    switch (to.data) {
        .error_set => |ts| {
            if (from.data == .error_set) return error_set_to(b, e, to, ts);
        },
        .error_union => |tu| {
            if (from.data == .error_union) {
                // E1!T → E2!T：值一样（或只差一个 const）、错误装得下
                const fu = from.data.error_union;
                if (fu.payload == tu.payload or types.can_requalify(fu.payload, tu.payload)) {
                    const c = coerce(b, mk_at(b, fu.set, e.span, .undef), tu.set); // 只为了照错误集的说法报
                    if (is_err(c.ty)) return c;
                    return cast_to(b, e, to, .error_set);
                }
                return mismatch(b, e, to);
            }
            if (from.data == .error_set) { // return error.x
                const c = coerce(b, e, tu.set);
                if (is_err(c.ty)) return c;
                return mk_at(b, to, e.span, .{ .err_wrap_err = c });
            }
            const inner = coerce(b, e, tu.payload); // T → E!T
            if (is_err(inner.ty)) return inner;
            return mk_at(b, to, e.span, .{ .err_wrap_ok = inner });
        },
        .optional => |elem| {
            if (from.data == .optional) { // ?*T → ?*const T、?[]u8 → ?[]const u8（表示一样）
                if (types.can_requalify(from.data.optional, elem)) return cast_to(b, e, to, .slice_to_const);
                return mismatch(b, e, to);
            }
            const inner = coerce(b, e, elem); // T → ?T：先落到 T 上再包
            if (is_err(inner.ty)) return inner;
            return mk_at(b, to, e.span, .{ .opt_wrap = inner });
        },
        else => {},
    }
    if (e.data == .str and to.data == .pointer and to.data.pointer.many and to.data.pointer.is_const and to.data.pointer.elem == b.tt().u8_t()) return cast_to(b, e, to, .slice_ptr);
    if (e.data == .str and to.data == .slice and to.data.slice.zero_end and to.data.slice.is_const and to.data.slice.elem == b.tt().u8_t()) return cast_to(b, e, to, .slice_to_const);
    if (from.data == .untyped_int) {
        if (e.data != .int) { // 没定类型的整数总是检查时折好的常量；折不出来的是前面报过错的
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        const v = e.data.int;
        if (to.is_int()) {
            if (!fits(v, to)) {
                b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant {v} doesn't fit in {tname(b, to)}").!);
                return mk_at(b, b.tt().error_t, e.span, .{ .int = v });
            }
            return mk_at(b, to, e.span, .{ .int = v });
        }
        if (to.is_float()) return land_rat(b, e, to, rat_of(b, e));
    }
    if (from.data == .untyped_float and to.is_float()) {
        if (e.data != .rat) { // 同上：没定类型的小数是折好的有理数
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        return land_rat(b, e, to, e.data.rat.*);
    }
    if (from.is_int()) {
        if (to.is_int() and int_widens(from, to)) return cast_to(b, e, to, .int_resize);
        if (to.is_float() and int_fits_float(from, to)) return cast_to(b, e, to, .int_to_float);
    }
    if (from.is_float() and to.is_float() and from.data.float != to.data.float and from.data.float.widens_to(to.data.float)) {
        if (!float_resize_ok(b, from, to, e.span)) return mk_at(b, b.tt().error_t, e.span, .undef);
        return cast_to(b, e, to, .float_resize);
    }
    switch (from.data) {
        .pointer => |fp| {
            switch (to.data) {
                .pointer => |tp| {
                    if (tp.many and !fp.many and fp.elem.data == .array and fp.elem.data.array.elem == tp.elem and (tp.is_const or !fp.is_const) and (tp.is_volatile or !fp.is_volatile)) return cast_to(b, e, to, .ptr_cast);
                    if (types.can_requalify(from, to)) return cast_to(b, e, to, .slice_to_const);
                    if (!tp.many and !fp.many and tp.elem == b.tt().anyopaque() and (tp.is_const or !fp.is_const) and (tp.is_volatile or !fp.is_volatile) and fp.elem.data != .function) return cast_to(b, e, to, .ptr_cast);
                },
                .slice => |ts| {
                    if (!fp.many and !fp.is_volatile and fp.elem.data == .array and fp.elem.data.array.elem == ts.elem and (ts.is_const or !fp.is_const)) return cast_to(b, e, to, .array_ptr_to_slice);
                },
                else => {},
            }
        },
        .slice => if (types.can_requalify(from, to)) return cast_to(b, e, to, .slice_to_const),
        else => {},
    }
    return mismatch(b, e, to);
}

// 二元运算两边落到同一个类型上（字面量跟着另一边；同符号的窄的加宽）
// p 是指向数组的指针（不是多个的），数组的元素和切片 s 的一样
fn array_ptr_of(p: *Type, s: *Type) bool {
    if (p.data != .pointer or p.data.pointer.many) return false;
    const e = p.data.pointer.elem;
    return e.data == .array and e.data.array.elem == s.data.slice.elem;
}

pub fn unify(b: *Body, x: **hir.Expr, y: **hir.Expr, op_span: ast.Span) bool {
    const ta = x.*.ty;
    const tb = y.*.ty;
    if (is_err(ta) or is_err(tb)) return false;
    if (ta == tb) return true;
    if (ta.data == .noreturn or tb.data == .noreturn) return true;
    if ((ta.distinct_name != null or tb.distinct_name != null) and !ta.is_untyped() and !tb.is_untyped()) {
        rep(b, "S002", op_span, $"this mixes {tname(b, ta)} and {tname(b, tb)} (a distinct type doesn't mix with others; convert one with 'as')");
        return false;
    }
    if (ta.data == .error_set and tb.data == .error_set) { // e == error.x：小的落到大的上
        const sa = ta.data.error_set;
        const sb = tb.data.error_set;
        if (sa.subset_of(sb) and !sb.subset_of(sa)) x.* = coerce(b, x.*, tb) else y.* = coerce(b, y.*, ta);
        return !is_err(x.*.ty) and !is_err(y.*.ty);
    }
    if (ta.is_untyped() and tb.is_untyped()) { // 一个整数一个小数：整数变成（精确的）小数
        if (ta.data == .untyped_int) {
            x.* = rat_expr(b, x.*.span, rat_of(b, x.*));
        } else {
            y.* = rat_expr(b, y.*.span, rat_of(b, y.*));
        }
        return true;
    }
    if (ta.is_untyped()) {
        x.* = coerce(b, x.*, tb);
        return !is_err(x.*.ty);
    }
    if (tb.is_untyped()) {
        y.* = coerce(b, y.*, ta);
        return !is_err(y.*.ty);
    }
    if (ta.data == .slice and tb.data == .slice and ta.data.slice.elem == tb.data.slice.elem) {
        if (ta.data.slice.is_const) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
        return true;
    }
    if (ta.data == .pointer and tb.data == .pointer) {
        const pa = ta.data.pointer;
        const pb = tb.data.pointer;
        if (pa.elem == pb.elem and pa.many == pb.many and pa.is_const != pb.is_const) {
            if (pa.is_const) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
            return !is_err(x.*.ty) and !is_err(y.*.ty);
        }
    }
    if (ta.is_int() and tb.is_int()) {
        if (ta.data.int.is_signed != tb.data.int.is_signed) {
            rep(b, "S008", op_span, $"signed and unsigned integers don't mix ({tname(b, ta)} and {tname(b, tb)}); convert one side with 'as'");
            return false;
        }
        if (ta.data.int.bits >= tb.data.int.bits) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
        return true;
    }
    if (ta.is_float() and tb.is_float()) { // 往不丢信息的一边变；f16 和 bf16 谁也装不下谁
        if (tb.data.float.widens_to(ta.data.float)) {
            y.* = coerce(b, y.*, ta);
        } else if (ta.data.float.widens_to(tb.data.float)) {
            x.* = coerce(b, x.*, tb);
        } else {
            rep(b, "S008", op_span, $"{tname(b, ta)} and {tname(b, tb)} don't mix (neither holds every value of the other); convert one side with 'as'");
            return false;
        }
        return true;
    }
    // 切片和指向数组的指针（word == &buf）：指针转成切片（同传参）
    if (ta.data == .slice and array_ptr_of(tb, ta)) {
        y.* = coerce(b, y.*, ta);
        return !is_err(y.*.ty);
    }
    if (tb.data == .slice and array_ptr_of(ta, tb)) {
        x.* = coerce(b, x.*, tb);
        return !is_err(x.*.ty);
    }
    rep(b, "S002", op_span, $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)}");
    return false;
}
