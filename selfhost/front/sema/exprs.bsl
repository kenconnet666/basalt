//*
表达式：字面量、名字、运算和常量的折叠、as、字段和下标、切片、
落地（coerce）和两边统一（unify）。结构体 / 联合 / 数组的字面量在 literals.bsl，可选和错误在 optionals.bsl，位字段和位标志在 bitfields.bsl。
*//

import .code_index.{
    force_type_members, index_guessed_member, is_placeholder_type, set_tentative, index_binding, index_expr,
    index_member, index_builtin, index_callee, index_untyped_global, index_untyped_local, probing, probe_names,
    probe_module, probe_type, probe_tags, probe_defaults, probe_wants, probe_builtin, builtin_detail,
    builtin_type_detail
};
import std.core.mem;
import std.core.fmt;
import std.core.math;
import std.core.text.ascii;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok, tok_text};
import basalt.syntax.zig;
import .hir;
import .query_probe;
import .types;
import .regions;
import .spelling;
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

// for x in xs { … } 写在值的位置上（界面里一串孩子）：手边有个东西带着 each(一串, |x| => …) 方法的，说用它
fn each_way(b: *Body, f: ast.For) ?[]const u8 {
    if (f.operands.len != 1 or f.captures.len != 1) return null;
    var i = b.names.items.len;
    while (i > 0) {
        i -= 1;
        const l = b.names.items[i].local;
        const t = if (l.ty.data is .pointer p) p.elem else l.ty;
        const nd = t.named() ?? continue;
        const d = nd.generic_fns.get("each") ?? continue;
        if (!ast.receives(d, nd.display)) continue;
        const from = b.x.c.span_text(b.at(f.operands[0].span));
        return fmt.alloc_print(b.al(), $"make one for each: '{l.name}.each({from}, |{f.captures[0].name}| => …)'");
    }
    return null;
}

// n 是 of（if / switch，可以套着）的一个分支
fn is_branch(of: ?*ast.Node, n: *ast.Node) bool {
    const x = of ?? return false;
    if (x == n) return true;
    switch (x.data) {
        .if_expr => |f| return is_branch(f.then, n) or is_branch(f.otherwise, n),
        .switch_expr => |s| {
            for p in s.prongs { if (is_branch(p.body, n)) return true; }
            return false;
        },
        else => return false,
    }
}

pub fn check(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const e = check_node(b, n, expected);
    const c = b.x.c;
    if (c.w.opts.index != null) index_expr(b, n, e); // LSP 的索引：类型、名字 → 声明
    // LSP：出错的调用常是被调的或者一个实参不对就返回了、后面的没查（占位的实例、试查里最常见）：被调的名字记进索引、
    // 实参试查一遍。套着出错的调用每层都再查一遍，限三层，免得指数地多
    if ((c.w.opts.index != null or c.w.opts.probe != null)
            and is_err(e.ty)
            and n.data == .call
            and c.fallback_depth < 3) {
        c.fallback_depth += 1;
        index_callee(b, n.data.call.callee);
        for arg in n.data.call.args { shadow_expr(b, arg); }
        c.fallback_depth -= 1;
    }
    return e;
}

// LSP：成员（字段、枚举成员、联合变体）用到的地方 → 声明。shorthand：简写的 .x，同时是同名局部变量的用处。
// 那一段写的得是这个名字：#field(v, f.name) 的 f.name 是算出来的（每个实例一个名字），不是哪个字段的用处——登记了的话
// 找引用把它列在每个字段下面，改名把 f.name 换成新名字；直接写成字符串的（#field(v, "x")）登记引号里面那一段
pub fn member_use(b: *Body, name_span: ast.Span, t: *Type, name: []const u8, short: bool) void {
    if (b.x.c.w.opts.index == null) return;
    var at = b.at(name_span);
    const units = b.x.c.w.prog.units.items;
    if (at.unit < units.len and at.end <= units[at.unit].text.len and at.begin < at.end) {
        const written = units[at.unit].text[at.begin..at.end];
        if (written.len == name.len + 2 and written[0] == '"' and written[1 .. written.len - 1] == name) {
            at.begin += 1;
            at.end -= 1;
        } else if (!written.ends_with(name) or (written.len != name.len and written.len != name.len + 1)) {
            return; // 不是这个名字，也不是前面带一个点的 .x
        }
    }
    index_member(b.x.c, at, t, name, short, written_field(b, name_span, t, name));
}

// 没写类型的结构体（.{ .d, .how }）的字段没有声明：同一个函数里写这个样子的字面量里那个名字就是。几处写了一样的，
// 取前面最近的一处（c.on(.{ .d }, |x, _| => x.d) 的 x.d 就是同一句里的 .d）；只看同一个函数——别的函数体改了以后
// 这里不重查，指过去的位置会对不上
fn written_field(b: *Body, use: ast.Span, t: *Type, name: []const u8) Span {
    if (t.data != .struct_ or t.data.struct_.shape != .anon) return .{};
    const i = t.data.struct_.field_index(name) ?? return .{};
    var root = b;
    while (root.parent) |p| { root = p; }
    var best: ?ast.Span = null;
    for s in root.shapes.items {
        if (s.ty != t) continue;
        const at = s.names[i];
        const was = best ?? {
            best = at;
            continue;
        };
        const before = at.begin <= use.begin;
        const was_before = was.begin <= use.begin;
        // 前面的取最近的；都在后面（先用后写，少见）取最早的
        if (if (before) !was_before or at.begin > was.begin else !was_before and at.begin < was.begin) best = at;
    }
    return b.at(best ?? return .{});
}

/// 写了一个没写类型的结构体字面量（各字段的名字按字段的顺序）
pub fn note_shape(b: *Body, t: *Type, names: []const ast.Span) void {
    if (b.x.c.w.opts.index == null or names.len == 0) return;
    for n in names { if (n.end <= n.begin) return; } // 合成出来的
    var root = b;
    while (root.parent) |p| { root = p; }
    for s in root.shapes.items { if (s.ty == t and s.names[0].begin == names[0].begin) return; } // lambda 的体试查过一遍
    root.shapes.push(b.al(), .{ .ty = t, .names });
}

fn check_node(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    switch (n.data) {
        .field, .index, .slice, .deref, .unwrap_error, .call => {
            mark_query_nullable(b, n);
            if (pending_opt_link(b, n)) |link| return opt_chain(b, n, link);
        },
        else => {},
    }
    switch (n.data) {
        .int_lit => |text| return int_lit(b, n, text),
        .float_lit => |text| return float_lit(b, n, text, expected),
        .comptime_expr => |value| { // comptime e：检查时就算，结果是常量
            const outer = b.computing;
            b.computing = true;
            const e = check(b, value, expected);
            b.computing = outer;
            if (is_err(e.ty) or e.ty.is_untyped() or is_constant(e)) return e;
            return ct_eval(b, e, b.at(n.span), false) ?? error_expr(b, n.span);
        },
        .slice => |se| return slice_expr(b, n, se),
        .deref => |base| {
            const ptr = check(b, base, null);
            if (is_err(ptr.ty)) return error_expr(b, n.span);
            if (expected == null or expected.data != .vector)
                if (fixed_slice(ptr)) |len| return array_from(b, ptr, len, n.span);
            if (ptr.ty.data != .pointer or ptr.ty.data.pointer.many) {
                const load = if (expected != null and expected.data == .vector and ptr.ty.data == .slice)
                    fmt.alloc_print(
                        b.al(), $" (a vector is read from a slice with '#load({tname(b, expected)}, xs[i..])')"
                    )
                    else if (ptr.ty.data == .optional and ptr.ty.data.optional.data == .pointer) fmt.alloc_print(
                        b.al(),
                        $", which may be null: write '{text_of(b, ptr)}.!.*' when you know it isn't, or 'if ({text_of(b, ptr)}) |p| …'"
                    )
                    else "";
                rep(b, "S002", n.span, $"'.*' needs a single-item pointer, found {tname(b, ptr.ty)}{load}");
                return error_expr(b, n.span);
            }
            return mk(b, ptr.ty.data.pointer.elem, n.span, .{ .deref = ptr });
        },
        .char_lit => |ch| return mk(b, tt.untyped_int_t, n.span, .{ .int = ch as i512 }),
        .string_lit => |s| {
            braces_without_dollar(b, n, s);
            return mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = s });
        },
        .istring => |parts| {
            if (expected) |x| if (x.data == .int and x.data.int.bits == 8 and !x.data.int.is_signed) { // out.push($"…")
                rep(
                    b, "S002", n.span,
                    $"expected {tname(b, x)}, found a piece of text (on the end of a List(u8) it goes with 'print($\"…\")', one byte with 'push(c)')"
                );
                return error_expr(b, n.span);
            };
            // 洞都是编译期就知道的：就是一个字符串常量（有运行时的洞的不当值：不偷偷分配，syntax.md 第 15 节）
            const v = ct_istring(
                b, parts,
                // 已经写在收插值字符串的调用里了，只是套在 if / switch 的分支里：说怎么挪
                if (is_branch(
                    b.interp_arg, n
                )) "an interpolated string has to be the argument itself, not a branch of 'if' / 'switch' (put the condition around the call: 'if (c) f($\"…\") else f($\"…\")', or into a hole: '{if (c) \"a\" else \"b\"}'); used as a value it"
                else "an interpolated string used as a value (to build one at run time, write 'fmt.alloc_print(a, $\"…\")' or 'fmt.buf_print(&buf, $\"…\")')"
            ) ?? return error_expr(b, n.span);
            return mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = v });
        },
        .bool_lit => |v| return mk(b, tt.bool_t, n.span, .{ .bool_ = v }),
        .null_lit => {
            if (expected != null) {
                if (expected.data == .union_ and expected.data.union_.choice) {
                    if (expected.data.union_.variant_index("null")) |i|
                        return mk(b, expected, n.span, .{ .union_init = .{ .variant = i as u32, .payload = null } });
                    rep(b, "S002", n.span, $"'{tname(b, expected)}' does not include null");
                    return error_expr(b, n.span);
                }
                if (expected.data == .optional) return mk(b, expected, n.span, .opt_none);
                if (is_err(expected)) return error_expr(b, n.span);
                if (expected.data == .anyval) return mk(b, b.tt().optional(b.tt().anyval_t), n.span, .opt_none); // #StructField 的 .default：落到 .type 上时再定
                if (expected.data == .error_union and expected.data.error_union.payload.data == .optional) { // !?T：没错、是 null
                    return mk(b, expected, n.span, .{ .err_wrap_ok = mk(
                        b, expected.data.error_union.payload, n.span, .opt_none
                    ) });
                }
                if (expected.data == .slice) { // var xs: []u8 = null
                    rep(
                        b, "S002", n.span,
                        $"'null' needs an optional type ('?T'), but {tname(b, expected)} is expected: an empty one is '&.{{}}'"
                    );
                    b.x.c.guess("write '&.{}'", b.at(n.span), "&.{}");
                    return error_expr(b, n.span);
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
            if (expected == null or !is_err(expected)) rep(
                b, "S002", n.span,
                $"'undefined' needs a type to land on: a variable's initial value, a field, or an argument"
            );
            return error_expr(b, n.span);
        },
        .ident => |name| return ident(b, n, name, expected),
        .binary => |bin| return binary(b, n, bin, expected),
        .is_bind => |x| {
            rep(
                b, "S002", x.name.span,
                $"'{x.name.name}' can only be named where the test has to hold: an 'if' or 'while' condition, or a part of an 'and' with more after it"
            );
            _ = check(b, x.is, null);
            return error_expr(b, n.span);
        },
        .unary => |u| return unary(b, n, u, expected),
        .as_expr => |a| return as_expr(b, n, a),
        .call => |c| {
            const e = call(b, n, c, expected);
            regions.note_call(b, e);
            return e;
        },
        .field => |f| return field(b, n, f, expected),
        .index => |ix| return index(b, n, ix),
        .enum_lit => |name| {
            if (choice_literal(b, n, expected)) |e| return e;
            return enum_lit(b, n, name, expected);
        },
        .unwrap_error => |base| return unwrap_error(b, n, base),
        .catch_expr => |c| return catch_expr(b, n, c, expected),
        .try_expr => |v| return try_expr(b, n, v, expected),
        .error_lit => |name| return error_lit(b, n, name, expected),
        .return_expr, .break_expr, .continue_expr, .unreachable_lit => return diverging(b, n),
        .block => |blk| return branch_exit(b, n, blk),
        .anon_init => |items| {
            if (choice_literal(b, n, expected)) |e| return e;
            return anon_init(b, n, items, expected);
        },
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
        .in_expr => |ie| return in_expr(b, n, ie),
        .query => |q| return query_value(b, n, q),
        .ptr_type => |pt| {
            // (*p).x、*p = 1（C 的写法）：p 是个变量，这里的 *p 是“指向 p 的指针”这个类型
            if (pt.elem.data == .ident and !pt.many and b.find_local(pt.elem.data.ident) != null) {
                const name = pt.elem.data.ident;
                rep(
                    b, "S002", n.span,
                    $"'*{name}' is a pointer type here: what '{name}' points at is '{name}.*' (its fields are reached directly, '{name}.x')"
                );
                b.x.c.fix(
                    fmt.alloc_print(b.al(), $"write '{name}.*'"), b.at(n.span), fmt.alloc_print(b.al(), $"{name}.*")
                );
                return error_expr(b, n.span);
            }
            return type_value(b, resolve_type(b.ctx(), n), n.span);
        },
        .self_type, .slice_type, .array_type, .optional_type, .error_union_type, .fn_type => return type_value(
            b, resolve_type(b.ctx(), n), n.span
        ), // ?f.type、[]T：类型当值（只在编译期有）
        .container_type, .distinct_type, .interface_type => { // 类型函数里造的类型（return struct { … };）：名字是实例的名字（同 #Struct）
            const f = b.func;
            if (f == null) {
                // 模块级 if 选类型时没有函数上下文。只返回错误占位类型会让布局计算把它当成零字节。
                rep(
                    b, "S005", n.span,
                    $"declare the type before using it in an expression: 'const Name = struct {{ … }};'"
                );
                return error_expr(b, n.span);
            }
            if (!in_type_fn(b)) {
                rep(
                    b, "S005", n.span,
                    $"a type written in a function is declared: 'const Name = struct {{ … }};' (or returned from a type function)"
                );
                return error_expr(b, n.span);
            }
            const t = local_type(with_consts(b, n), n, f.display, f.symbol, f.decl.name_span, f.owner, f, &.{}); // 名字的位置是类型函数的名字（不是整个 struct { … }：LSP 里它会盖住里面所有的名字）
            // 占位实例：返回的类型里没人用的方法也查（LSP 的着色、悬停、跳转，basalt check 的错）。只管占位实例自己，不管它里面用到的别的实例：
            // 方法又返回这个函数的别的实例时（Bound(Q) 里 fn paged(self) Bound(Paged(Q))），个个都查就没有尽头，内存一直涨（12-22 出过）
            if (f.placeholder and b.x.c.w.opts.probe == null) force_type_members(b.x.c.w, t);
            return type_value(b, t, n.span);
        },
        .range, .switch_range => {
            rep(
                b, "S002", n.span,
                $"a range 'a..b' goes in a 'for', a slice ('xs[a..b]') or a switch prong, not where a value is expected"
            );
            return error_expr(b, n.span);
        },
        .while_loop, .for_loop => {
            const how = if (n.data is .for_loop f) each_way(b, f.*) else null;
            rep(
                b, "S002", n.span,
                $"a loop isn't a value; {how ?? "use a variable or return the result from a function"}"
            );
            return error_expr(b, n.span);
        },
        .infer_type => |name| {
            if (bound(b.x, name)) |v| { // Mat($R, $C)、[$N]T：推出来的个数
                if (v.* != .ty) return ident(b, n, name, expected);
            }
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
    if (expected != null and expected.is_float()) return land_rat(b, lit, expected, r);
    return lit;
}

// 没定类型的小数常量（值放在 World.consts 里）
pub fn rat_expr(b: *Body, span: Span, r: math.RatBig) *hir.Expr {
    const p = mem.create(b.al(), math.RatBig);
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

// 一位数字的值（十六进制的字母不分大小写；别的字符在词法里就排除了）
fn digit_value(ch: u8) u64 {
    return if (ch >= '0' and ch <= '9') ch - '0'
        else if (ch >= 'a' and ch <= 'f') ch - 'a' + 10
        else if (ch >= 'A' and ch <= 'F') ch - 'A' + 10
        else 0;
}

fn int_lit(b: *Body, n: *ast.Node, text: []const u8) *hir.Expr {
    var base: i512 = 10;
    var digits = text;
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'o' or text[1] == 'b')) {
        base = if (text[1] == 'x') 16 else if (text[1] == 'o') 8 else 2;
        digits = text[2..];
    }
    // 装得进 u64 的（几乎全部）先在 u64 里算，不用 i512 的乘
    var small: u64 = 0;
    var in_u64 = true;
    for ch in digits {
        if (ch == '_') continue;
        const m = #checked_mul(small, base as u64);
        if (m == null) {
            in_u64 = false;
            break;
        }
        const s = #checked_add(m, digit_value(ch));
        if (s == null) {
            in_u64 = false;
            break;
        }
        small = s;
    }
    if (in_u64) return mk(b, b.tt().untyped_int_t, n.span, .{ .int = small as i512 });
    var v: i512 = 0;
    var ok = true;
    for ch in digits {
        if (ch == '_') continue;
        const d: i512 = digit_value(ch);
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
    if (probing(b.x.c, name)) probe_names(b.ctx(), b, false, expected); // LSP 的补全
    if (b.find_local(name)) |l| {
        l.used = true;
        if (l.stale != null and !b.quiet_stale) report_stale(b, l, n.span);
        if (b.ct_values.get(l)) |v| { // 没定类型的局部常量：值，位置换成这里
            index_untyped_local(b, n.span, l, v.ty);
            return mk(b, v.ty, n.span, v.data);
        }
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
            rep(
                b, "S002", n.span, $"'{name}' is the pasted block: it can only be called here (not stored or passed on)"
            );
            return error_expr(b, n.span);
        }
    }
    if (name == "_") {
        rep(b, "S001", n.span, $"'_' discards a value: it can only be assigned to ('_ = f();')");
        return error_expr(b, n.span);
    }
    if (bound(b.x, name)) |v| {
        index_binding(b.x.c, b.at(n.span), name, v.*); // comptime 参数 / 泛型的绑定在函数体里用到：登记给 LSP（悬停显示绑的值，跳到参数的声明）
        return switch (v.*) {
            .int => |iv| mk(b, iv.ty, n.span, .{ .int = iv.v as i512 }),
            .bool_ => |x| mk(b, b.tt().bool_t, n.span, .{ .bool_ = x }),
            .str => |s| mk_at(
                b,
                b.tt().slice(b.tt().u8_t(), true),
                if (s.at.end > s.at.begin) s.at else b.at(n.span),
                .{ .str = s.text }
            ), // 位置是调用处的字面量
            .ty => |t| type_value(b, t, n.span),
            .expr => mk(b, v.expr.ty, n.span, v.expr.data), // 绑定的常量（结构体这些）：照它的值
        };
    }
    if (member_here(b.x, name)) |m| {
        if (m.kind == .type) return type_value(b, m.ty, n.span);
        return if (m.global) |g| global_ref(b, g, n.span, n.span) else error_expr(b, n.span);
    }
    const found = lookup(b.x.c, name, b.at(n.span));
    if (found == null or found.kind == .fn_) { // 模块里同名的常量、变量不给它让位
        if (fn_of_type(b, name, false)) |f| return fn_value_of(b, f, name, n.span, expected);
    }
    if (found) |s| {
        if (s.kind == .global) resolve(b.x.c, s);
        switch (s.kind) {
            .global => {
                const g = s.global ?? return error_expr(b, n.span);
                deprecated_use(b.x.c, decl_deprecated(s.decl), name, b.at(n.span));
                return global_ref(b, g, n.span, n.span);
            },
            .ctor => rep(
                b, "S026", n.span,
                $"'{name}' is generic: give its parameters, '{spelling.with_params(b.x.c, name, s.decl)}'"
            ),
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
    if (fn_of_type(b, name, true)) |f| return fn_value_of(b, f, name, n.span, expected);
    if (b.tt().builtin(name)) |t| return type_value(b, t, n.span); // i32 当值
    if (spelling.missing_import(b.x.c, b.at(n.span), name, "name")) return error_expr(b, n.span);
    if (expected) |want| { // const c: Color = red;：这里要的是个枚举、它有这个成员——差的是前面的点
        const et = if (want.data == .optional) want.data.optional else want;
        if (et.data == .enum_ and et.data.enum_.member_index(name) != null) {
            rep(
                b, "S001", n.span, $"unknown name '{name}': a member of {tname(b, et)} is written with a dot, '.{name}'"
            );
            const at = b.at(n.span);
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write '.{name}'"),
                .{ .unit = at.unit, .begin = at.begin, .end = at.begin },
                "."
            );
            return error_expr(b, n.span);
        }
    }
    if (b.x.c.w.signing) |f| { // fn f(n: usize) [n]u8：签名里的类型只能用编译期参数
        for p in f.decl.params {
            if (p.name != name or f.unit != b.x.c.unit) continue;
            rep(
                b, "S001", n.span,
                $"unknown name '{name}': the parameter has its value only when the program runs; one used in a type is written 'comptime {name}: …'"
            );
            const at = b.at(p.span);
            b.x.c.fix("write 'comptime'", .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, "comptime ");
            return error_expr(b, n.span);
        }
    }
    if (through_receiver(b, n, name)) return error_expr(b, n.span);
    if (spelling.std_path(b.x.c, b.at(n.span))) |path| {
        rep(b, "S001", n.span, $"unknown name '{name}': {path.how}");
        path.offer(b.x.c);
        return error_expr(b, n.span);
    }
    if (spelling.name_elsewhere(name)) |how| {
        rep(b, "S001", n.span, $"unknown name '{name}': {how}");
        return error_expr(b, n.span);
    }
    if (ascii.is_upper(name[0])) if (spelling.type_from_std(name)) |x| { // StringBuilder.init(a)、Vec.new()
        rep(b, "S001", n.span, $"unknown name '{name}': {x.how}");
        return error_expr(b, n.span);
    };
    spelling.rep_like(b, "S001", n.span, $"unknown name '{name}'", name, spelling.of_name(b.x, b, name, false));
    return error_expr(b, n.span);
}

// 模块里的名字当值（geo.counter、#field(geo, "counter")）：别的模块 pub 的全局变量；geo.dot 函数当值；geo.Vec2 类型当值
pub fn module_member_value(
    b: *Body, m: *Symbol, base: *ast.Node, name: []const u8, span: ast.Span, name_span: ast.Span, expected: ?*Type
) *hir.Expr {
    const s = module_member(b.x, m, base, name, name_span, false) ?? return error_expr(b, span);
    switch (s.kind) {
        .global => {
            const g = s.global ?? return error_expr(b, span);
            deprecated_use(b.x.c, decl_deprecated(s.decl), name, b.at(span));
            return global_ref(b, g, span, name_span);
        },
        .fn_ => {
            if (s.generic) {
                rep(
                    b, "S026", span,
                    $"'{name}' is generic; it can't be used as a value (call it, or wrap the call in a lambda)"
                );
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
pub fn type_member_value(
    b: *Body, t: *Type, name: []const u8, span: ast.Span, name_span: ast.Span, expected: ?*Type
) *hir.Expr {
    if (is_err(t)) return error_expr(b, span);
    if (type_member(b.x.c.w, t, name)) |m| {
        if (m.kind == .type) return type_value(b, m.ty, span);
        return if (m.global) |g| global_ref(b, g, span, name_span) else error_expr(b, span);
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
    // i32.max、u64.MAX、f64.infinity：别的语言里类型上的最大 / 最小值
    if (t.is_int() or t.is_float()) {
        if (spelling.limit_elsewhere(name, .type)) |how| {
            rep(b, "S012", name_span, $"{tname(b, t)} has no member \'{name}': {how}");
            return error_expr(b, span);
        }
    }
    spelling.no_member(b, "S012", name_span, $"{tname(b, t)} has no member \'{name}'", t, name, true);
    if (is_placeholder_type(t)) index_guessed_member(b, name_span, t, name, .field); // Ops.dialect、Q.Row 当值：类型参数的成员
    return error_expr(b, span);
}

// 读一个全局变量；没定类型的模块常量不生成变量，读到的地方直接是它的值。at 是写它名字的地方（lib.major 里的 major）：
// 没定类型的常量的用处登记在那里（登记在整个 lib.major 上会和 lib 的着色撞在同一个开头，名字就没颜色了）
fn global_ref(b: *Body, g: *hir.Global, span: ast.Span, at: ast.Span) *hir.Expr {
    const t = g.ty;
    if (t == null) return error_expr(b, span); // 只解析声明（不查函数体、初值）时没写类型的是空的
    if (t.is_untyped()) { // 没定类型的常量总带着算好的初值
        const init = g.init.!;
        index_untyped_global(b, at, g);
        return mk(b, init.ty, span, init.data);
    }
    if (types.comptime_only(t) and !g.is_mut and g.init != null) { // 只在编译期有的常量（放着类型、枚举字面量的结构体）：用的地方直接是它的值，取字段在检查时折掉
        const init = g.init;
        index_untyped_global(b, at, g); // 同上：HIR 里没有 .global，用处单独记
        return mk(b, init.ty, span, init.data);
    }
    return mk(b, t, span, .{ .global = g });
}

// .名字：期望的类型是枚举时是它的成员、联合时是不带载荷的变体；不是成员时是声明字面量（类型里这个类型的常量，syntax.md 第 5.4 节）
fn enum_lit(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    if (probing(b.x.c, name)) probe_type(b.x.c, expected, true); // .探针：期望的类型的成员、变体、常量
    const t = expected;
    // 没有期望的类型（泛型的参数、$T 的匿名结构体的字段）：枚举字面量，只在编译期有（同 Zig；ORM 的 query.one(Company, .{ .from = .company_id })）
    if (t == null or t.data == .enum_literal) return mk(b, b.tt().enum_literal_t, n.span, .{ .str = name });
    if (t.data == .error_) { // 期望的类型出错了（另一边查不出来：#type_kind(f.type) == .optional）：不再报，照样暂定登记
        if (b.x.c.w.opts.index != null) { // LSP：剪掉的分支里试查的 .walk = .above 这类：暂定登记成枚举成员（着色），真查过的登记优先
            if (name_span_at_end(b, n.span, name)) |at| {
                const was_t = set_tentative(b.x.c, true);
                index_builtin(
                    b.x.c,
                    b.at(at),
                    fmt.alloc_print(b.al(), $".{name} (its type isn't known here)"),
                    .enum_member,
                    .{}
                );
                _ = set_tentative(b.x.c, was_t);
            }
        }
        return error_expr(b, n.span);
    }
    switch (t.data) {
        .optional => |inner| { // ?E 上的 .red：落到 E 再包成可选（同 Zig）
            if (inner.data != .optional) return coerce(b, enum_lit(b, n, name, inner), t);
        },
        .error_union => |eu| return coerce(b, enum_lit(b, n, name, eu.payload), t), // !T 上的 .red：落到 T 再包
        .enum_ => |et| {
            if (et.member_index(name) == null and type_member(b.x.c.w, t, name) != null)
                return decl_const(b, t, n, name);
            return enum_member(b, t, name, n.span);
        },
        .union_ => |ut| {
            if (ut.variant_index(name) == null and type_member(b.x.c.w, t, name) != null)
                return decl_const(b, t, n, name);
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
    if (m != null
            and m.kind == .global
            and m.global != null
            and m.global.ty == t
            and (m.is_pub or m.owner == b.x.c.unit))
        return global_ref(b, m.global, n.span, n.span);
    rep(b, "S012", n.span, $"'{tname(b, t)}' has no pub constant '{name}' of type {tname(b, t)}");
    return error_expr(b, n.span);
}

// 声明字面量找的类型：期望的类型（?T / !T 看 T）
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
            rep(
                b, "S006", n.span,
                $"'.{name}(…)' needs a type to land on: write 'Type.{name}(…)' or give the variable a type"
            );
        } else if (!is_err(expected)) {
            rep(
                b, "S002", n.span,
                $"'.{name}(…)' calls a function of the expected type, and {tname(b, expected)} has none"
            );
        }
        return null;
    }
    const f = method_of(b.x.c.w, t, name);
    const ok = f != null
        and f.ty != null
        and yields(f.ty.data.function.ret, t)
        and (f.unit == b.x.c.unit or f.decl.is_pub);
    if (!ok) {
        if (t.data == .union_ and t.data.union_.variant_index(name) != null) { // .negate(x)：别的语言里造联合体的值
            rep(
                b, "S012", n.span,
                $"'{name}' is a variant of {tname(b, t)}, not a function: with its value it's written '.{{ .{name} = … }}'"
            );
            return null;
        }
        if (f == null and name in .{ "init", "new", "create" } and all_defaults(t)) { // HashMap(K, V) = .init(a)
            const d = method_of(b.x.c.w, t, "deinit"); // deinit(a)：自己不记着分配器，要用时才给
            const memory = d != null and d.decl.params.len > 1;
            rep(
                b, "S012", n.span,
                $"{tname(b, t)} has no '{name}': it starts empty, '= .{{}};'{if (memory) ", and the calls that need memory take the allocator (put(a, …), deinit(a))" else ""}"
            );
            return null;
        }
        rep(b, "S012", n.span, $"'{tname(b, t)}' has no pub function '{name}' returning {tname(b, t)}");
        return null;
    }
    return f;
}

// 返回（或者就是）这个类型：T、?T、!T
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

// 查询条件里 ?T 比 T：x != null and x.! op y（没有值算不成立，== 和 != 都一样，同 SQL 的 NULL 比较是 unknown）；两边都是 ?T 或都不是给 null，照常处理
fn null_lifted(b: *Body, c: hir.CmpOp, x: **hir.Expr, y: **hir.Expr, span: ast.Span) ?*hir.Expr {
    const xo = x.*.ty.data == .optional and !x.*.ty.is_optional_pointer();
    const yo = y.*.ty.data == .optional and !y.*.ty.is_optional_pointer();
    if (xo == yo) return null;
    const tt = b.tt();
    const pre = new_block(b, span);
    var o = if (xo) hoist(b, x.*, pre, "__opt") else hoist(b, y.*, pre, "__opt");
    const payload = o.ty.data.optional;
    var v = mk(b, payload, span, .{ .opt_value = .{ .opt = o, .checked = false } });
    var other = if (xo) y.* else x.*;
    if (other.ty.is_untyped()) other = coerce(b, other, payload);
    if (other.ty != payload) return null; // 对不上 T：照常报不能比较
    const lhs = if (xo) v else other;
    const rhs = if (xo) other else v;
    const cmp = number_compare(b, c, lhs, rhs, span);
    const has = mk(b, tt.bool_t, span, .{ .opt_has = o });
    return with_pre(b, pre, mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = true, .lhs = has, .rhs = cmp } }), span);
}

fn plain_optional(t: *const Type) bool {
    return t.data == .optional and !t.is_optional_pointer();
}

// 能直接用 == 比的：数、布尔、枚举、指针、错误、字符串
fn directly_equal(t: *const Type) bool {
    return t.is_numeric() or t.data == .bool_ or t.data == .pointer or t.data == .enum_ or t.data == .error_set
        or types.is_string(t);
}

// 逐个比才知道的：向量（每个分量都一样）、数组、元组
fn spread_out(t: *const Type) bool {
    return t.data == .vector or t.data == .array or (t.data == .struct_ and t.data.struct_.structural());
}

// 可空里面的值能不能比：上面那些，或者类型自己写了 ==（@derive(.eq) 也算）
fn payload_equal(b: *Body, t: *Type, span: ast.Span) bool {
    if (directly_equal(t) or op_type(t, &.{"operator=="}) != null) return true;
    const probe = mk(b, t, span, .undef);
    return spread_out(t) and value_eq(b, probe, probe, span) != null;
}

fn same_payload(b: *Body, x: *hir.Expr, y: *hir.Expr, span: ast.Span) *hir.Expr {
    if (directly_equal(x.ty)) return number_compare(b, .eq, x, y, span);
    if (spread_out(x.ty)) return value_eq(b, x, y, span) ?? error_expr(b, span);
    // 类型有名字但没写 ==：照不带可空时那样报（以前不报、留下一个出错的表达式，生成的 IR 不合法）
    return overloaded_binary(b, "operator==", x, y, span, span) ?? no_op(b, x.ty, "operator==", span, y);
}

// ?T == T：没有值就不等于任何值（同 Zig），!= 正好反过来；两边各算一次、先左后右。载荷不能直接比的给 null，照常报。
// 两边都是 ?T：都没有值算相等，只有一边有不相等
fn optional_equal(b: *Body, c: hir.CmpOp, x: *hir.Expr, y: *hir.Expr, span: ast.Span) ?*hir.Expr {
    const xo = plain_optional(x.ty);
    if (xo and x.ty == y.ty) return both_optional_equal(b, c, x, y, span);
    if (xo == plain_optional(y.ty)) return null;
    const payload = if (xo) x.ty.data.optional else y.ty.data.optional;
    const plain = if (xo) y else x;
    if (!payload_equal(b, payload, span) or (plain.ty != payload and !plain.ty.is_untyped())) return null;
    const tt = b.tt();
    const pre = new_block(b, span);
    const lhs = hoist(b, if (xo) x else coerce(b, x, payload), pre, "__left");
    const rhs = hoist(b, if (xo) coerce(b, y, payload) else y, pre, "__right");
    const opt = if (xo) lhs else rhs;
    const has = mk(b, tt.bool_t, span, .{ .opt_has = opt });
    const value = mk(b, payload, span, .{ .opt_value = .{ .opt, .checked = false } });
    const same = same_payload(b, value, if (xo) rhs else lhs, span);
    const both = mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = true, .lhs = has, .rhs = same } });
    const false_ = mk(b, tt.bool_t, span, .{ .bool_ = false });
    return with_pre(
        b,
        pre,
        if (c == .eq) both else mk(b, tt.bool_t, span, .{ .compare = .{ .op = .eq, .lhs = both, .rhs = false_ } }),
        span
    );
}

fn both_optional_equal(b: *Body, c: hir.CmpOp, x: *hir.Expr, y: *hir.Expr, span: ast.Span) ?*hir.Expr {
    const payload = x.ty.data.optional;
    if (!payload_equal(b, payload, span)) return null;
    const t = b.tt().bool_t;
    const pre = new_block(b, span);
    const lhs = hoist(b, x, pre, "__left");
    const rhs = hoist(b, y, pre, "__right");
    const has = mk(b, t, span, .{ .opt_has = lhs });
    const alike = mk(b, t, span, .{ .compare = .{
        .op = .eq,
        .lhs = has,
        .rhs = mk(b, t, span, .{ .opt_has = rhs })
    } });
    const v = mk(b, payload, span, .{ .opt_value = .{ .opt = lhs, .checked = false } });
    const w = mk(b, payload, span, .{ .opt_value = .{ .opt = rhs, .checked = false } });
    // 一样有、一样没有，而且（没有，或者值相等）
    const none = mk(b, t, span, .{ .compare = .{ .op = .eq, .lhs = has, .rhs = mk(b, t, span, .{ .bool_ = false }) } });
    const same = same_payload(b, v, w, span);
    const inner = mk(b, t, span, .{ .logical = .{ .is_and = false, .lhs = none, .rhs = same } });
    const all = mk(b, t, span, .{ .logical = .{ .is_and = true, .lhs = alike, .rhs = inner } });
    const out = if (c == .eq) all
        else mk(b, t, span, .{ .compare = .{ .op = .eq, .lhs = all, .rhs = mk(b, t, span, .{ .bool_ = false }) } });
    return with_pre(b, pre, out, span);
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
    if (op == .add and types.is_string(t)) { // "a" + "b"：别的语言里拼文本的写法
        rep(
            b, "S002", span,
            $"'+' needs numbers, found {tname(b, t)}{if (as_text(b, true) != null) joined_text(b, true) else ": text isn't joined with '+' ('++' joins text known when compiling; at run time it allocates: use fmt.alloc_print or a List)"}"
        );
        joined_fix(b, true);
        return false;
    }
    if (types.is_string(t) and (op == .mul or op == .rem)) { // "ab" * 3、"%d items" % n：别的语言里重复、格式化文本的写法
        const how = if (op == .mul) "to repeat text write 's.repeat(a, n)' (it allocates); to print a line of dashes give a width and what fills it: $\"{\"\":-<40}\""
            else "values go into text inside a $\"…\" string: $\"{n} items\"";
        rep(b, "S002", span, $"'{name}' needs {what}, found {tname(b, t)}: {how}");
        return false;
    }
    if (is_float and op == .rem) {
        rep(
            b, "S002", span,
            $"'%' needs integers, found {tname(b, t)}: for floats write 'x.wrap(y)' (the result is in [0, y))"
        );
        return false;
    }
    const unwrap = switch (t.data) { // 里面是数：差的是先把它取出来
        .optional => " (it may be null: give a default with '??', or unwrap it with '.!' or 'if (x) |v|')",
        .error_union => " (it may be an error: handle it with 'try', 'catch' or '.!')",
        else => "",
    };
    const flags = if (t.data == .enum_ and name in .{ "|", "&", "^", "~" })
        ": an enum whose members combine is declared with '@flags' in front" else "";
    rep(b, "S002", span, $"'{name}' needs {what}, found {tname(b, t)}{unwrap}{flags}");
    return false;
}

// 普通和复合加减对 [*]T 都按元素计数。只允许能无损落到 usize 的无符号量。
pub fn pointer_offset(b: *Body, node: *ast.Node) *hir.Expr {
    const amount = check(b, node, null);
    if (amount.ty.is_untyped() or (amount.ty.is_int() and !amount.ty.data.int.is_signed))
        return coerce(b, amount, b.tt().usize_t());
    if (!is_err(amount.ty))
        rep(b, "S002", node.span, $"a [*]T moves by an unsigned integer (usize), found {tname(b, amount.ty)}");
    return error_expr(b, node.span);
}

// 移位的位数：无符号整数（字面量落成 u32）；常量的不能超过位宽（饱和的不查）
pub fn shift_amount(b: *Body, e0: *hir.Expr, lhs: *Type, saturating: bool) *hir.Expr {
    var e = e0;
    if (e.ty.data == .untyped_int) e = coerce(b, e, b.tt().int_t(32, false, false));
    if (!e.ty.is_int() or e.ty.data.int.is_signed) {
        if (!is_err(e.ty))
            b.x.c.err(
                "S002", e.span,
                fmt.alloc_print(b.al(), $"the shift amount must be an unsigned integer, found {tname(b, e.ty)}")
            );
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (lhs.is_int() and !saturating and e.data == .int) {
        const bits = lhs.data.int.bits;
        if (e.data.int >= (bits as i512)) {
            b.x.c.err(
                "S007", e.span,
                fmt.alloc_print(b.al(), $"shifting {tname(b, lhs)} by {e.data.int} bits (must be less than {bits})")
            );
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
    const name = fmt.alloc_print(b.al(), $"operator{tok_text(bin.op)}");
    const x = check(b, bin.lhs, null);
    if (is_err(x.ty)) {
        skip_expr(b, bin.rhs);
        return error_expr(b, n.span);
    }
    if (flags_enum(x.ty)
            and (bin.rhs.data == .enum_lit or bin.rhs.data == .anon_init)
            and (bin.op == .u_cup or bin.op == .u_cap or bin.op == .u_oplus)) {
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
        rep(
            b, "S002", bin.rhs.span,
            $"'|>' puts the left side in as the first argument of a call: write 'x |> f(a)' (that's 'f(x, a)') or 'x |> f'"
        );
        skip_expr(b, bin.lhs);
        skip_expr(b, bin.rhs);
        return error_expr(b, n.span);
    }
    return check(b, call, expected);
}

fn piped(a: mem.Allocator, lhs: *ast.Node, rhs: *ast.Node, span: ast.Span) ?*ast.Node {
    const node = mem.create(a, ast.Node);
    switch (rhs.data) {
        .call => |c| node.* = .{
            .span,
            .data = .{ .call = .{ .callee = c.callee, .args = with_first(a, lhs, c.args) } }
        },
        .builtin_call => |c| node.* = .{
            .span,
            .data = .{ .builtin_call = .{
                .name = c.name,
                .args = with_first(a, lhs, c.args),
                .keep = c.keep
            } }
        },
        .ident, .field => node.* = .{
            .span,
            .data = .{ .call = .{ .callee = rhs, .args = with_first(a, lhs, &.{}) } }
        },
        else => return null,
    }
    return node;
}

fn with_first(a: mem.Allocator, first: *ast.Node, rest: []*ast.Node) []*ast.Node {
    const out = mem.alloc(a, *ast.Node, rest.len + 1);
    out[0] = first;
    for r, i in rest, [0..) { out[i + 1] = r; }
    return out;
}

// 能做内建的 ** 的：整数、浮点、没定类型的数、浮点的向量
fn pow_operand(t: *Type) bool {
    return t.is_int()
        or t.is_float()
        or t.data == .untyped_int
        or t.data == .untyped_float
        or (t.data == .vector and types.scalar_of(t).is_float());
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
    const hint: ?*Type = if (expected != null) (if (expected.is_int()
        or expected.is_float()
        or (expected.data == .vector and types.scalar_of(expected).is_float())) expected
        else null)
        else null;
    if (bin.lhs.data is .anon_init items) if (expected != null and expected.data == .array and items.len == 1) { // Zig 的 .{0} ** 40
        const new = all_same(b, tname(b, expected), b.x.c.span_text(b.at(items[0].value.span)));
        rep(b, "S012", bin.op_span, $"nothing repeats an array here: the same value everywhere is '{new}'");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        return error_expr(b, n.span);
    };
    var x = check(b, bin.lhs, operand_hint(bin.lhs, hint));
    if (is_err(x.ty)) {
        skip_expr(b, bin.rhs);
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
        const by_y: ?*Type = if (y.ty.is_float() or y.ty.data == .vector) y.ty
            else if (x.ty.data == .untyped_float or y.ty.data == .untyped_float) tt.f64_t()
            else null;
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
                rep(
                    b, "S007", bin.rhs.span,
                    $"a negative power of an integer isn't an integer: compute in floats ('x as f64')"
                );
                return error_expr(b, n.span);
            }
            y = coerce(b, y, tt.int_t(32, false, false));
        } else if (!y.ty.is_int() or y.ty.data.int.is_signed) {
            if (y.ty.is_int()) {
                rep(
                    b, "S002", bin.rhs.span,
                    $"the exponent of an integer power is an unsigned integer, found {tname(b, y.ty)}"
                );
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
        rep(
            b, "S002", bin.rhs.span,
            $"the exponent of a float power is a float or an integer of up to 32 bits: write 'n as i32' or 'n as f64'"
        );
        return error_expr(b, n.span);
    }
    // f128 的 pow 调 C 库的 powf128：只有 glibc 有（同 #pow）；f80 的调 powl，long double 不是 x87 的目标上算错
    const target = b.x.c.w.opts.target;
    if (target.is_x86() and !target.x87_long_double() and types.scalar_of(x.ty).data.float == .f80) {
        rep(
            b, "S002", bin.op_span,
            $"'**' on f80 calls the C library's powl, whose long double on {target.name()} is binary128, not x87's 80 bits; compute in f64 or f128"
        );
        return error_expr(b, n.span);
    }
    const no_libc = b.x.c.w.opts.nocrt and target.os != .windows; // 不链 C 库的构建（同 #pow，builtins.bsl）
    if (no_libc
            and (types.scalar_of(x.ty).data.float == .f128
                or (target.x87_long_double() and types.scalar_of(x.ty).data.float == .f80))) {
        rep(
            b, "S002", bin.op_span,
            $"'**' on {tname(b, x.ty)} calls the C library's pow, which isn't linked (the program is built without the C library); compute in f64, use an integer exponent, or link it with \"c\": {{ \"libc\": true }} in package.jsonc"
        );
        return error_expr(b, n.span);
    }
    if (!target.has_quad_math() and types.scalar_of(x.ty).data.float == .f128) {
        const instead = if (target.arch == .x86_64) "f80 or f64" else "f64";
        rep(
            b, "S002", bin.op_span,
            $"'**' on f128 calls the C library's powf128, which {target.no_quad_math()} doesn't have (x86_64's glibc does); compute in {instead}, or use an integer exponent"
        );
        return error_expr(b, n.span);
    }
    y = if (x.ty.data == .vector) broadcast(b, y, x.ty) else coerce(b, y, x.ty);
    if (is_err(y.ty)) return error_expr(b, n.span);
    return intrinsic(b, x.ty, n.span, .pow, &.{ x, y });
}

// 没定类型的常量的整数次幂：精确的有理数（指数太大的要写类型）
fn rat_power(b: *Body, x: *hir.Expr, e: i512, span: ast.Span) *hir.Expr {
    if (e > 4096 or e < -4096) {
        rep(
            b, "S007", span,
            $"the exponent is too large for an exact constant: give the base a type ('(x as f64) ** n')"
        );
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

// a ++ b：编译期拼字符串、数组、切片（syntax.md 第 8 节，同 Zig）：两边都要编译期就知道，结果是常量；
// 编译期跑的代码里（comptime { … }、类型函数）两边是字符串就行（属性里的值、comptime var：检查时还不是常量），交给解释器拼；
// 运行时拼要分配，写 fmt.alloc_print / List（看得出在哪里分配）
fn concat(b: *Body, n: *ast.Node, bin: ast.Binary) *hir.Expr {
    const x = joined_side(b, bin.lhs);
    const y = joined_side(b, bin.rhs);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, n.span);
    if (x.data == .str and y.data == .str)
        return mk(b, x.ty, n.span, .{ .str = fmt.alloc_print(b.al(), $"{x.data.str}{y.data.str}") });
    const xs = known_items(x);
    const ys = known_items(y);
    if (xs != null and ys != null) {
        const ea = joined_elem(x.ty);
        if (ea != joined_elem(y.ty)) {
            rep(
                b, "S002", bin.op_span,
                $"'++' joins arrays of the same element type: {tname(b, x.ty)} and {tname(b, y.ty)}"
            );
            return error_expr(b, n.span);
        }
        var items = List(*hir.Expr).init(b.al());
        items.append_slice(xs);
        items.append_slice(ys);
        const all = mk(b, b.tt().array(ea, items.items.len), n.span, .{ .array_init = items.to_owned_slice() });
        if (x.data == .array_init and y.data == .array_init) return all;
        return mk(b, b.tt().slice(ea, true), n.span, .{ .const_slice = all }); // 有一边是切片：结果也是切片，指着只读数据
    }
    if ((b.ct_block_depth != 0 or in_type_fn(b)) and types.is_string(x.ty) and types.is_string(y.ty)) {
        const args = mem.dupe(b.al(), *hir.Expr, &.{ x, y });
        return mk(b, b.tt().slice(b.tt().u8_t(), true), n.span, .{ .intrinsic = .{ .op = .str_concat, .args = args } });
    }
    rep(
        b, "S002", bin.op_span,
        $"'++' joins strings and arrays known when compiling, found {tname(b, x.ty)} and {tname(b, y.ty)}{joined_text(b, types.is_string(x.ty) and types.is_string(y.ty))}"
    );
    joined_fix(b, types.is_string(x.ty) and types.is_string(y.ty));
    return error_expr(b, n.span);
}

// n 是不是正在查的那条 a ++ b ++ c 里的一环（左边一层层套着的）
fn in_chain(top: ?*ast.Node, n: *ast.Node) bool {
    var at = top ?? return false;
    for _ in [0..64) {
        if (at == n) return true;
        const x = if (at.data is .binary q) q else return false;
        if (x.op != .plus_plus and x.op != .plus) return false;
        at = x.lhs;
    }
    return false;
}

// "worker " ++ id ++ " done" 整条写成插值 worker {id} done（引号里的样子）；both：两边都是文字，没有一段是引号里写的也算
fn as_text(b: *Body, both: bool) ?[]const u8 {
    var out = List(u8).init(b.al());
    var quoted = both;
    const Walk = struct {
        fn add(b: *Body, n: *ast.Node, out: *List(u8), quoted: *bool) bool {
            if (n.data is .binary x)
                if (x.op == .plus_plus or x.op == .plus) return add(b, x.lhs, out, quoted)
                    and add(b, x.rhs, out, quoted);
            const src = b.x.c.span_text(b.at(n.span));
            if (n.data != .string_lit and n.data != .istring) {
                out.append_slice(fmt.alloc_print(b.al(), $"{{{src}}}"));
                return !src.contains("\n");
            }
            const from: usize = if (src.starts_with("$")) 2 else 1;
            if (src.len < from + 1 or src[from - 1] != '"') return false; // 多行的
            quoted.* = true;
            const inner = src[from .. src.len - 1];
            out.append_slice(if (from == 2) inner else inner.replace(b.al(), "{", "{{").replace(b.al(), "}", "}}"));
            return true;
        }
    };
    if (!Walk.add(b, b.joining ?? return null, &out, &quoted) or !quoted) return null;
    return out.items;
}

fn joined_text(b: *Body, both: bool) []const u8 {
    const text = as_text(b, both) ?? "";
    if (text.len == 0 or text.len > 60) return " (at run time it allocates: use fmt.alloc_print or a List)";
    return fmt.alloc_print(
        b.al(), $": values go inside the text, '$\"{text}\"' (to keep the result, 'fmt.alloc_print(a, $\"…\")')"
    );
}

// 正写在 println( 里的直接换；别处的结果多半要留着，看得见分配器的写 fmt.alloc_print：是猜的
fn joined_fix(b: *Body, both: bool) void {
    const text = as_text(b, both) ?? return;
    const whole = b.at(b.joining.!.span);
    const c = b.x.c;
    const before = c.w.prog.units.items[whole.unit].text[0 .. whole.begin as usize].trim_end();
    const new = fmt.alloc_print(b.al(), $"$\"{text}\"");
    if (before.ends_with("print(") or before.ends_with("println(") or before.ends_with("#panic("))
        return c.fix("put the values inside the text", whole, new);
    const alloc = mem_allocator(c.w) ?? return;
    const a = visible_allocator(b, alloc) ?? return;
    c.guess("build it with fmt.alloc_print", whole, fmt.alloc_print(b.al(), $"fmt.alloc_print({a}, {new})"));
}

// 左边是能写的切片时，右边照只读的查：只是比一比（xs == (if (on) "a" else "b")），不管写不写得了
fn readable(b: *Body, t: *Type) *Type {
    return if (t.data is .slice s and !s.is_const) b.tt().slice(s.elem, true) else t;
}

// 整个写在 comptime 后面的（comptime base ++ css(…)）：两边的函数调用也现在就算，不用各写一个 comptime
fn joined_side(b: *Body, n: *ast.Node) *hir.Expr {
    const e = ct_joined(b, check(b, n, null));
    if (!b.computing or is_constant(e) or is_err(e.ty) or b.ct_block_depth != 0 or in_type_fn(b)) return e;
    return ct_eval(b, e, b.at(n.span), false) ?? error_expr(b, n.span);
}

// 编译期就知道的数组、指着这样的数组的切片（编译期跑出来的 []const T）里的每一个
fn known_items(e: *hir.Expr) ?[]const *hir.Expr {
    if (!is_constant(e)) return null;
    if (e.data is .array_init xs) return xs;
    if (e.data is .const_slice s) if (s.data is .array_init xs) return xs;
    return null;
}

fn joined_elem(t: *Type) *Type {
    return if (t.data is .slice s) s.elem else t.data.array.elem;
}

/// n 是单个的字（'x'），或者两支都是的 if（if (on) 'x' else ' '）：改成文字怎么写（"x"、if (on) "x" else " "）；别的是 null。
/// 单个的字是数，要文字的地方写了它时拿来当改法
pub fn char_text(b: *Body, n: *const ast.Node) ?[]const u8 {
    const text = b.x.c.w.prog.units.items[b.at(n.span).unit].text;
    if (n.data == .char_lit) {
        const inner = text[n.span.begin + 1 .. n.span.end - 1];
        const same = if (inner == "\"") "\\\"" else if (inner == "\\'") "'" else inner;
        return fmt.alloc_print(b.al(), $"\"{same}\"");
    }
    const i = if (n.data is .if_expr v) v else return null;
    const other = i.otherwise ?? return null;
    const x = char_text(b, i.then) ?? return null;
    const y = char_text(b, other) ?? return null;
    return fmt.alloc_print(
        b.al(),
        $"{text[n.span.begin..i.then.span.begin]}{x}{text[i.then.span.end..other.span.begin]}{y}{text[other.span.end..n.span.end]}"
    );
}

// a and b、a or b。pre：if / while 的条件里 and 串着的几段，x is T 名字 的隐藏变量声明在它里面；别处是 null
fn logical(b: *Body, n: *ast.Node, bin: ast.Binary, pre: ?*hir.Block) *hir.Expr {
    const is_and = bin.op == .kw_and;
    const errors = b.x.c.w.errors;
    const x = condition_part(b, bin.lhs, pre);
    // 左边编译期就知道、已经定了结果（false and / true or）：右边不查也不生成（同 Zig；和编译期就知道条件的 if 一样只查走得到的）
    const k0 = b.known_choice(x, errors);
    if (k0 != null and k0 != is_and) {
        mark_used_in(b, bin.rhs); // 右边出现的变量算用过
        shadow_expr(b, bin.rhs); // 语言服务器仍然索引短路右侧的引用，不生成运行时代码。
        return mk_at(b, b.tt().bool_t, x.span, .{ .bool_ = k0 });
    }
    // 右边只在左边为真（and）/ 假（or）时才算：按这个收窄
    const saved = b.facts.items.len;
    b.assume_choice(x, is_and);
    const y = if (is_err(x.ty) and !is_and) expr(b, bin.rhs, null) else condition_part(b, bin.rhs, pre);
    b.facts.items = b.facts.items[0..saved];
    if (is_err(x.ty) and !is_and) return error_expr(b, n.span); // m.get(w) or 0：说过该写 ??，整个不再当 bool 报一遍
    return mk(b, b.tt().bool_t, n.span, .{ .logical = .{ .is_and, .lhs = x, .rhs = y } });
}

// 条件里的一段：x is T 名字 只在 and 串着的位置取名字
fn condition_part(b: *Body, n: *ast.Node, pre: ?*hir.Block) *hir.Expr {
    if (pre) |p| {
        if (n.data is .is_bind x) return is_named(b, n, x, p);
        if (n.data is .binary bin) {
            if (bin.op == .kw_and) return logical(b, n, bin, p);
        }
    }
    return expr(b, n, b.tt().bool_t);
}

/// 条件里有没有要取名字的 x is T 名字（and 串着的位置上）
pub fn names_in(n: *const ast.Node) bool {
    return switch (n.data) {
        .is_bind => true,
        .binary => |x| x.op == .kw_and and (names_in(x.lhs) or names_in(x.rhs)),
        else => false,
    };
}

/// if / while 的条件是 and 串、里面有 x is T 名字：名字在它后面的几段和 then 里看得见。隐藏变量和名字声明在 pre 里（没赋值），
/// 走到那一段才赋；bound 是取的名字，进 then 时放回作用域里
pub fn named_condition(b: *Body, n: *ast.Node, pre: *hir.Block, bound: *[]Scoped) *hir.Expr {
    const from = b.names.items.len;
    b.push_scope();
    const e = condition_part(b, n, pre);
    bound.* = mem.dupe(b.al(), Scoped, b.names.items[from..]);
    b.pop_scope();
    return e;
}

// 条件以外的 and 串（const over = h is .edge k and k == i;）：名字只在它后面的几段看得见，整串算完就没了
fn named_chain(b: *Body, n: *ast.Node) *hir.Expr {
    const pre = new_block(b, n.span);
    b.push_scope();
    const e = condition_part(b, n, pre);
    b.pop_scope();
    return if (pre.stmts.items.len == 0) e else stmt_expr(b, b.tt().bool_t, n.span, pre, e);
}

fn is_named(b: *Body, n: *ast.Node, x: ast.IsBind, pre: *hir.Block) *hir.Expr {
    const bool_t = b.tt().bool_t;
    const run = new_block(b, n.span);
    var payload: ?*hir.Expr = null;
    const has = is_binding(b, x.is, x.name, run, &payload) ?? {
        bind_capture(b, x.name, null, run); // 报过了：名字照样登记，后面不接着报
        return error_expr(b, n.span);
    };
    for *s in run.stmts.items { // 声明提到外面，这里只赋值
        if (s.*.data is .var_ v) {
            if (v.init) |value| {
                pre.stmts.push(b.al(), var_stmt(b, n.span, v.local, null));
                s.* = st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, v.local, n.span), .rhs = value } });
            }
        }
    }
    const test = if (run.stmts.items.len == 0) has else stmt_expr(b, bool_t, n.span, run, has);
    if (x.name.name == "_" or payload == null) return test;
    const l = declare_local(b, x.name.name, x.name.span, payload.!.ty, false);
    pre.stmts.push(b.al(), var_stmt(b, x.name.span, l, null));
    const take = new_block(b, n.span);
    take.stmts.push(
        b.al(), st(b, x.name.span, .{ .assign = .{ .lhs = local_ref(b, l, x.name.span), .rhs = payload.! } })
    );
    const yes = stmt_expr(b, bool_t, n.span, take, mk(b, bool_t, n.span, .{ .bool_ = true }));
    return mk(b, bool_t, n.span, .{ .logical = .{ .is_and = true, .lhs = test, .rhs = yes } });
}

// x.len 没带括号、len 是方法：只收接收者的带改法（补上 ()）
fn method_as_field(b: *Body, nd: *const types.Named, name: []const u8, name_span: ast.Span) void {
    const known = nd.methods.get(name);
    const inside = if (known != null and known.decl.params.len == 1) "" else "…";
    rep(b, "S012", name_span, $"'{name}' is a method; call it: '{name}({inside})'");
    const m = known ?? return;
    if (m.decl.params.len != 1) return;
    const at = b.at(name_span);
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"call it: '{name}()'"),
        .{ .unit = at.unit, .begin = at.end, .end = at.end },
        "()"
    );
}

fn binary(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type) *hir.Expr {
    const k = bin.op;
    if (k == .kw_is) return choice_test(b, n, before_narrowing(check(b, bin.lhs, null)), bin.rhs, .eq);
    if (k == .question2) {
        loose_default(b, bin);
        return coalesce_expr(b, n, bin);
    }
    if (k == .kw_and and names_in(n)) return named_chain(b, n);
    if (k == .kw_and or k == .kw_or) return logical(b, n, bin, null);
    if (cmp_op(k)) |c| return compare(b, n, bin, c);
    if (k == .shl or k == .shr or k == .shl_pipe) {
        const sop: hir.BinOp = if (k == .shl) .shl else if (k == .shl_pipe) .shl_sat else .shr;
        const sname = fmt.alloc_print(b.al(), $"operator{tok_text(k)}");
        var x = check(b, bin.lhs, null);
        if (op_type(x.ty, &.{sname}) != null) return op_binary(b, sname, x, bin.rhs, null, n.span, bin.op_span);
        const y = check(b, bin.rhs, null);
        if (op_type(y.ty, &.{sname}) != null) return op_binary(b, sname, x, null, y, n.span, bin.op_span);
        if (x.ty.data == .vector or y.ty.data == .vector) return vector_binary(b, sop, x, y, n.span, bin.op_span);
        if (x.ty.data == .untyped_int) {
            if (y.ty.data == .untyped_int and y.data == .int)
                return fold_untyped(b, sop, x.data.int, y.data.int, n.span);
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
        return mk(b, x.ty, n.span, .{ .binary = .{
            .op = sop,
            .lhs = x,
            .rhs = shift_amount(b, y, x.ty, sop == .shl_sat)
        } });
    }
    const chain = b.joining;
    if ((k == .plus_plus or k == .plus) and !in_chain(chain, n)) b.joining = n;
    defer b.joining = chain;
    if (k == .plus_plus) return concat(b, n, bin);
    if (k == .pipe_gt) return pipe(b, n, bin, expected);
    if (k == .star_star) return power(b, n, bin, expected);
    if (bin.rhs.data is .as_expr a) if (enum_cast(b, a.ty)) { // i % 3 as Color：as 先结合，成了 i % (3 as Color)
        const all = b.x.c.span_text(b.at(bin.lhs.span.to(a.value.span)));
        const new = fmt.alloc_print(b.al(), $"({all}) as {n_text(b, a.ty.span)}");
        rep(b, "S002", bin.rhs.span, $"'as' binds tighter than '{tok_text(k)}': write '{new}'");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        shadow_expr(b, bin.lhs);
        return error_expr(b, n.span);
    };
    const op = arith_op(k);
    if (op == null) return symbol_binary(b, n, bin); // 比较、逻辑、移位、++、?? 上面都处理了，剩下的是算术和新符号
    const hint: ?*Type = if (expected != null) (if (expected.is_int()
        or expected.is_float()
        or flags_enum(expected)) expected
        else null)
        else null;
    const opname = fmt.alloc_print(b.al(), $"operator{tok_text(k)}");
    if (bin.lhs.data == .anon_init) return literal_first(b, n, bin, op, opname, expected);
    var x = check(b, bin.lhs, operand_hint(bin.lhs, hint));
    if (op_type(x.ty, &.{opname}) != null) return op_binary(b, opname, x, bin.rhs, null, n.span, bin.op_span);
    if (x.ty.data == .vector)
        return vector_binary(b, op, x, check(b, bin.rhs, beside_vector(b, bin.rhs, x.ty)), n.span, bin.op_span); // 向量 / 矩阵：另一边是标量时广播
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
    if (wrap and x.ty.data == .untyped_int and hint != null and hint.is_int()) x = coerce(b, x, hint);
    if (!x.ty.is_untyped() and !arith_ok(b, op, x.ty, bin.op_span)) {
        skip_expr(b, bin.rhs); // 左边错了也不查右边：右边用到的变量照样算用过（不连带报“没用过”）
        return error_expr(b, n.span);
    }
    var y = check(b, bin.rhs, if (x.ty.is_untyped()) operand_hint(bin.rhs, hint) else x.ty);
    if (y.ty.data == .vector) return vector_binary(b, op, x, y, n.span, bin.op_span); // 2.0 * v
    if (op_type(y.ty, &.{opname}) != null) return op_binary(b, opname, x, null, y, n.span, bin.op_span); // 2 * v
    if (x.ty.is_decimal() or y.ty.is_decimal()) return decimal_binary(b, op, x, y, n.span, bin.op_span); // 十进制：调 std.core.decimal
    if (x.ty.is_fixed() or y.ty.is_fixed()) return fixed_binary(b, op, x, y, n.span, bin.op_span); // 定点：raw 上的整数运算、smul.fix / sdiv.fix
    if (op == .add and types.is_string(y.ty) and !is_err(x.ty)) { // count + " items"
        _ = arith_ok(b, op, y.ty, bin.op_span);
        return error_expr(b, n.span);
    }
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

// .{ 1, 2, 3 } + v：字面量写在左边的照右边认；右边是个数的（.{ 1, 2, 3 } * k）照外面要的向量认
fn literal_first(
    b: *Body, n: *ast.Node, bin: ast.Binary, op: hir.BinOp, opname: []const u8, expected: ?*Type
) *hir.Expr {
    const want = if (expected) |t| (if (t.data == .vector) t else null) else null;
    const y = check(b, bin.rhs, if (want) |t| beside_vector(b, bin.rhs, t) else null);
    const own = op_type(y.ty, &.{opname}) != null;
    const like = if (y.ty.data == .vector or own) y.ty else want;
    const x = check(b, bin.lhs, like);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, n.span);
    if (own) return op_binary(b, opname, x, null, y, n.span, bin.op_span);
    if (x.ty.data == .vector) return vector_binary(b, op, x, y, n.span, bin.op_span);
    _ = arith_ok(b, op, x.ty, bin.op_span);
    return error_expr(b, n.span);
}

// 向量的另一边要什么类型：多半照向量（v * .{ 1, 2, 3 } 要它），有一支看得出是数的 if（v * (if (c) shade(p) else 1.0)）要一个分量的，
// 再广播——不然每一支都被要求是向量（2026-12-26，写着色器时撞到的）
fn beside_vector(b: *Body, n: *ast.Node, vt: *Type) *Type {
    if (n.data is .if_expr x) if (x.otherwise) |other| {
        if (scalar_side(b, x.then) or scalar_side(b, other)) return vt.data.vector.elem;
    };
    return vt;
}

fn scalar_side(b: *Body, n: *ast.Node) bool {
    return switch (n.data) {
        .int_lit, .float_lit => true,
        .unary => |u| scalar_side(b, u.operand),
        .binary => |x| scalar_side(b, x.lhs) and scalar_side(b, x.rhs),
        .if_expr => |x| {
            const other = x.otherwise ?? return false;
            return scalar_side(b, x.then) and scalar_side(b, other);
        },
        .ident => |name| {
            const l = b.find_local(name) ?? return false;
            return l.ty.is_float() or l.ty.is_int();
        },
        else => false,
    };
}

pub fn literal_tree(n: *ast.Node) bool {
    return switch (n.data) {
        .int_lit, .float_lit => true,
        .unary => |u| u.op == .minus and literal_tree(u.operand),
        .binary => |x| (x.op == .plus or x.op == .minus or x.op == .star or x.op == .slash or x.op == .star_star)
            and literal_tree(x.lhs)
            and literal_tree(x.rhs),
        else => false,
    };
}

// 带标签的联合上的 .名字：是哪个变体、它的标签值；不是这种写法或没有这个变体返回 null（报过了）
pub fn tagged_variant(b: *Body, ty: *Type, item: *ast.Node, variant: *u32) ?*hir.Expr {
    const ut = ty.data.union_;
    const name = item.data.enum_lit;
    if (probing(b.x.c, name)) probe_tags(b.x.c, ty, &.{});
    const i = ut.variant_index(name);
    if (i == null) {
        spelling.no_variant(b, item.span, ty, name);
        return null;
    }
    if (name_span_at_end(b, item.span, name)) |at| member_use(b, at, ty, name, false);
    variant.* = i as u32;
    const tag_t = ut.tag.!;
    return mk(b, tag_t, item.span, .{ .int = tag_t.data.enum_.members.items[i].value as i512 });
}

/// 前面判过 is、已经缩小成那一支的 u8 | bool：再问一遍 is（x is not u8 and x is bool）、和 null 比，问的是整个联合
pub fn before_narrowing(e: *hir.Expr) *hir.Expr {
    if (e.data is .payload p) if (p.base.data is .local l) {
        if (l.ty == p.base.ty and l.ty.data is .union_ u and u.choice) return p.base;
    };
    return e;
}

// is 用在不是联合的东西上：说该写什么。能直接比的（空值、枚举、错误、数）带改法：is 换成 ==、is not 换成 !=
fn not_a_union(b: *Body, n: *ast.Node, t: *Type, item: *ast.Node) void {
    if (t.data == .error_union) {
        rep(
            b, "S002", n.span,
            $"a {tname(b, t)} holds a value or an error: take it apart with 'if (x) |v| {{ … }} else |err| {{ … }}' (then 'err == error.name')"
        );
        return;
    }
    const compared = switch (t.data) {
        .optional => item.data == .null_lit,
        .struct_, .array, .slice, .vector => false,
        else => true
    };
    const why = if (compared) "compare with '=='"
        else if (t.data == .optional) "'!= null' asks whether it holds a value, 'if (x) |v|' names it"
        else "'is' asks which variant a union holds; values are compared with '=='";
    rep(b, "S002", n.span, $"'is' needs a union, found {tname(b, t)} ({why})");
    if (!compared) return;
    const gap = b.at(.{ .begin = n.data.binary.lhs.span.end, .end = item.span.begin });
    const text = b.x.c.w.prog.units.items[gap.unit].text[gap.begin..gap.end];
    if (!text.trim().starts_with("is")) return; // 有括号的不猜
    const op = if (text.contains("not")) "!=" else "==";
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{op}'"), gap, fmt.alloc_print(b.al(), $" {op} "));
}

/// 带标签的联合（union(enum)，不是 A | B）
pub fn tagged_union(t: *Type) bool {
    return t.data == .union_ and !t.data.union_.choice and t.data.union_.tag != null;
}

/// “?U 的 o 有值”：写成 != null 那样，后面的收窄（assume_choice）认得
pub fn has_value(b: *Body, o: *hir.Expr, span: ast.Span) *hir.Expr {
    const bool_t = b.tt().bool_t;
    return mk(b, bool_t, span, .{ .compare = .{
        .op = .ne,
        .lhs = mk(b, bool_t, span, .{ .opt_has = o }),
        .rhs = mk(b, bool_t, span, .{ .bool_ = false })
    } });
}

fn choice_test(b: *Body, n: *ast.Node, value: *hir.Expr, item: *ast.Node, op: hir.CmpOp) *hir.Expr {
    if (value.ty.data == .optional and item.data == .enum_lit and tagged_union(value.ty.data.optional)) { // ?U：没有值的不是
        const pre = new_block(b, n.span);
        const o = hoist(b, value, pre, "__opt");
        const v = mk_at(b, value.ty.data.optional, value.span, .{ .opt_value = .{ .opt = o, .checked = false } });
        const same = choice_test(b, n, v, item, op);
        if (is_err(same.ty)) return same;
        const both = mk(b, b.tt().bool_t, n.span, .{ .logical = .{
            .is_and = true, .lhs = has_value(b, o, n.span), .rhs = same
        } });
        return if (pre.stmts.items.len == 0) both else with_pre(b, pre, both, n.span);
    }
    if (value.ty.data == .union_
            and !value.ty.data.union_.choice
            and value.ty.data.union_.tag != null
            and item.data == .enum_lit) {
        var at: u32 = 0;
        const v = tagged_variant(b, value.ty, item, &at) ?? return error_expr(b, n.span);
        const tag = mk_at(b, value.ty.data.union_.tag.!, value.span, .{ .tag_of = value });
        return mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op, .lhs = tag, .rhs = v } });
    }
    if (value.ty.data != .union_ or !value.ty.data.union_.choice) {
        if (is_err(value.ty)) return error_expr(b, n.span);
        if (value.ty.data == .union_) rep(b, "S002", n.span, $"write the variant as .name: {tname(b, value.ty)}")
        else not_a_union(b, n, value.ty, item);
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
        const o = before_narrowing(check_optional(b, other));
        if (o.ty.data == .union_ and o.ty.data.union_.choice)
            return choice_test(b, n, o, if (bin.lhs.data == .null_lit) bin.lhs else bin.rhs, c);
        if (o.ty.data != .optional) {
            if (!is_err(o.ty))
                rep(b, "S002", bin.op_span, $"only an optional can be compared with 'null', found {tname(b, o.ty)}");
            return false_;
        }
        const has = mk(b, tt.bool_t, n.span, .{ .opt_has = o });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = has, .rhs = false_ } });
    }
    // .名字 跟着另一边的类型：在左边时先查右边（算的先后照旧是先左后右）
    const swapped = (bin.lhs.data == .enum_lit and bin.rhs.data != .enum_lit)
        or (bin.lhs.data == .error_lit and bin.rhs.data != .error_lit);
    const first = if (swapped) bin.rhs else bin.lhs;
    const second = if (swapped) bin.lhs else bin.rhs;
    var x = check(b, first, null);
    if (x.ty.data == .union_ and second.data == .enum_lit and eq_ne) { // s == .none：比标签
        const ut = x.ty.data.union_;
        const name = second.data.enum_lit;
        if (probing(b.x.c, name)) probe_tags(b.x.c, x.ty, &.{}); // LSP 的补全：带载荷的变体也能比标签
        const i = ut.variant_index(name);
        if (i == null) {
            spelling.no_variant(b, second.span, x.ty, name);
            return false_;
        }
        if (name_span_at_end(b, second.span, name)) |at| member_use(b, at, x.ty, name, false);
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
    const opname = cmp_operator_name(c); // 按比较的种类取名，不靠源码里运算符的位置取文本（内建方法展开出来的代码里那个位置不一定在这个文件里：LSP 里会读野指针）
    if (eq_ne and !swapped and x.ty.data == .struct_ and x.ty.data.struct_.structural())
        return struct_eq(b, bin.op, x, second, n.span, bin.op_span); // 元组：逐个元素比
    const derive_from: []const u8 = if (eq_ne) "operator==" else "operator<";
    if (!swapped and op_type(x.ty, &.{ opname, derive_from }) != null) { // 重载的比较（写了的，或者从 == / < 推出来的）
        const lands = second.data == .anon_init or second.data == .enum_lit or second.data == .null_lit; // 要照重载的参数落地
        const y = if (eq_ne and b.query_cmp == 0 and !lands) check(b, second, null) else null;
        if (y) |v| if (plain_optional(v.ty) and v.ty.data.optional == x.ty) { // T == ?T
            if (optional_equal(b, c, x, v, n.span)) |r| return r;
        };
        return op_compare(b, bin.op, x, second, y, n.span, bin.op_span);
    }
    // ?T 和 .名字、字面量比：照 T 查
    const like = if (eq_ne and plain_optional(x.ty)) x.ty.data.optional else x.ty;
    var y = check(b, second, if (x.ty.is_untyped()) null else readable(b, like));
    if (eq_ne and b.query_cmp == 0 and plain_optional(x.ty) and y.ty == x.ty.data.optional) { // ?T == T，T 写了 ==
        if (optional_equal(b, c, x, y, n.span)) |r| return r;
    }
    if (!swapped and op_type(y.ty, &.{opname}) != null) return op_binary(b, opname, x, null, y, n.span, bin.op_span);
    if (swapped) {
        const z = x;
        x = y;
        y = z;
    }
    if ((x.ty.data == .vector or y.ty.data == .vector) and !(eq_ne and (plain_optional(x.ty) or plain_optional(y.ty))))
        return vector_compare(b, c, x, y, n.span, bin.op_span); // 得到 bool 向量（一边是可空的：下面，得到一个 bool）
    // ?*T 和 ?*T / *T 比地址：可选的指针就是可空的指针，没有值的是 null（同 Zig、C 里比两个指针）
    const o: ?*Type = if (x.ty.is_optional_pointer()) x.ty else if (y.ty.is_optional_pointer()) y.ty else null;
    if (eq_ne and o != null) {
        const ot = o;
        const same_x = x.ty == ot or x.ty == ot.data.optional;
        const same_y = y.ty == ot or y.ty == ot.data.optional;
        if (same_x and same_y)
            return mk(b, tt.bool_t, n.span, .{ .compare = .{
                .op = c,
                .lhs = coerce(b, x, ot),
                .rhs = coerce(b, y, ot)
            } });
    }
    // 一边是 ?T、另一边是 T（或没定类型的常量）。平常只能比相等：没有值就不等于任何值（同 Zig），!= 正好反过来；
    // 查询的 where 照 SQL：没有值的哪种比较都不成立
    if (b.query_cmp != 0) {
        if (null_lifted(b, c, &x, &y, n.span)) |r| return r;
    } else if (eq_ne) {
        if (optional_equal(b, c, x, y, n.span)) |r| return r;
    }
    if (x.ty.is_decimal() or y.ty.is_decimal()) return decimal_compare(b, c, x, y, n.span, bin.op_span); // 按值比
    if (x.ty.is_fixed() or y.ty.is_fixed()) return fixed_compare(b, c, x, y, n.span, bin.op_span);
    if (!unify(b, &x, &y, bin.op_span)) return false_;
    const t = x.ty;
    if (eq_ne and t.data == .meta) { // f.type == i32：类型在编译期比
        if (x.data == .type_value and y.data == .type_value)
            return mk(b, tt.bool_t, n.span, .{ .bool_ = (x.data.type_value == y.data.type_value) == (c == .eq) });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } }); // 类型函数里 type 的变量：解释器比
    }
    if (eq_ne and t.data == .array) return array_eq(b, bin.op, x, y, n.span, bin.op_span);
    const ok = t.is_numeric()
        or (eq_ne
            and (t.data == .bool_
                or t.data == .pointer
                or t.data == .enum_
                or t.data == .error_set
                or types.is_string(t)));
    if (!ok) {
        // 比不了的常见几种说怎么办：接口的值没有相等，切片、数组按内容比是 std 的 eql
        // 指着数的两个指针（PriorityQueue、sort 的比较函数收的）：要比的是指着的
        const pointed = !eq_ne and t.data == .pointer and !t.data.pointer.many
            and (t.data.pointer.elem.is_int() or t.data.pointer.elem.is_float());
        const how = if (!eq_ne) (if (types.is_string(t)) ": strings are put in order with 'a.compare(b) < 0' (byte by byte)"
            else if (pointed) ": these are pointers; compare what they point at, 'a.* < b.*'"
            else if (t.data == .enum_) fmt.alloc_print(
                b.al(),
                $": an enum's members have no order of their own; compare their numbers, '{b.x.c.span_text(x.span)} as i32 {cmp_operator_text(c)} {b.x.c.span_text(y.span)} as i32'"
            )
            else "")
            else if (t.data == .interface_)
            ": an interface value is a pointer and a method table and has no '=='; compare something kept next to it (an id)"
            else if (t.data == .slice) ": slices compare by content with 'xs.eql(ys)'"
            else "";
        rep(b, "S002", bin.op_span, $"can't compare {tname(b, t)} with '{cmp_operator_text(c)}'{how}");
        if (!eq_ne and types.is_string(t))
            rewrite_comparison(b, n, bin, ".compare(", fmt.alloc_print(b.al(), $") {cmp_operator_text(c)} 0"))
        else if (eq_ne and t.data == .slice) rewrite_comparison(b, n, bin, ".eql(", ")");
        if (pointed) b.x.c.w.fix("compare what they point at", &.{
            .{ .span = b.at(.{ .begin = bin.lhs.span.end, .end = bin.lhs.span.end }), .text = ".*" },
            .{ .span = b.at(.{ .begin = bin.rhs.span.end, .end = bin.rhs.span.end }), .text = ".*" }
        });
        return false_;
    }
    if (t.is_untyped()) { // 两个没定类型的常量比较：落成 i64 / f64 再比（#expect 照样打出两边的值）；落不下精确值的
        // （很大的整数、f64 写不出的小数）编译期精确地比（数的类型 ②）
        const to = if (t.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t();
        if (!exact_in(b, x, to) or !exact_in(b, y, to)) {
            if (x.data == .int and y.data == .int)
                return mk(b, tt.bool_t, n.span, .{ .bool_ = cmp_holds(
                    c, if (x.data.int < y.data.int) -1 else if (x.data.int > y.data.int) 1 else 0
                ) });
            if ((x.data == .int or x.data == .rat) and (y.data == .int or y.data == .rat))
                return mk(b, tt.bool_t, n.span, .{ .bool_ = cmp_holds(c, rat_of(b, x).cmp(rat_of(b, y))) });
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

fn new_node(b: *Body, span: ast.Span, data: ast.Data) *ast.Node {
    const n = mem.create(b.al(), ast.Node);
    n.* = .{ .span, .data };
    return n;
}

// if 当值（syntax.md 第 9 节）：要有 else；条件编译期就知道时只查走得到的那支；一支是 null、没有期望的类型时另一支的类型包成可选（同 Zig）
fn if_value(b: *Body, n: *ast.Node, i: ast.If, expected0: ?*Type) *hir.Expr {
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const tt = b.tt();
    var expected = expected0;
    const soft = expected != null and b.only_hint == n; // else if：expected 是前一支的类型，字面量照它落，不硬转
    const other = i.otherwise;
    if (other == null) { // 正在写的一行多半还没写到 else：条件和前一支照样试查（补全、着色）
        rep(b, "S002", n.span, $"'if' used as a value needs an 'else' (where nothing is fine too: 'else null')");
        var whole = i;
        whole.otherwise = new_node(b, n.span, .error_node);
        const node = new_node(b, n.span, .{ .if_expr = whole });
        mark_used_in(b, node);
        shadow_typed(b, node, expected0); // .pos = if (on) .| ：前一支照要的类型补
        return error_expr(b, n.span);
    }
    const pre = new_block(b, n.span);
    const then_hint = branch_hint(b, i.then); // 两边是块时第一句的 #branch_hint
    const else_hint = branch_hint(b, other);
    var cond: *hir.Expr = undefined;
    var payload: ?*hir.Expr = null;
    var err: ?*hir.Expr = null;
    var bound: []Scoped = &.{};
    if (i.capture != null or i.else_capture != null) {
        cond = cond_capture(b, i.cond, i.capture, i.else_capture, pre, &payload, &err)
            ?? mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    } else {
        const errors = b.x.c.w.errors;
        cond = named_condition(b, i.cond, pre, &bound);
        const known = b.known_choice(cond, errors);
        if (known != null and bound.len == 0) { // 条件编译期就知道（builtin.os == .windows、常量）：同 if 语句，只查走得到的那支
            const yes = known;
            mark_used_in(b, if (yes) other else i.then);
            shadow_typed(b, if (yes) other else i.then, expected);
            const v = check(b, if (yes) i.then else other, expected);
            return if (expected) |t| (if (soft) v else coerce(b, v, t)) else v;
        }
    }
    const hint = expected;
    const has_null = i.then.data == .null_lit or other.data == .null_lit;
    if (soft and has_null) expected = optional_of(b, expected.!);
    // then 的捕获只在 then 里，else 的只在 else 里
    const tb = new_block(b, i.then.span);
    const ebk = new_block(b, other.span);
    const then_null = expected == null and i.then.data == .null_lit and other.data != .null_lit;
    var x: *hir.Expr = undefined;
    var y: *hir.Expr = undefined;
    const then_empty = expected == null and needs_target(i.then) and !needs_target(other) and other.data != .null_lit;
    if (then_empty) { // &.{} 在 then 那支：同上，要别的那支的类型
        y = if_branch(b, cond, false, other, i.else_capture, err, ebk, null, bound);
        if (is_err(y.ty) or (!y.ty.is_untyped() and y.ty.data != .noreturn)) expected = y.ty; // 报过错的照给：字面量不再说缺类型
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected, bound);
    } else if (then_null) { // null 在 then 那支：先查 else 那支，拿它的类型
        y = if_branch(b, cond, false, other, i.else_capture, err, ebk, null, bound);
        if (is_err(y.ty) or (!y.ty.is_untyped() and y.ty.data != .noreturn)) expected = optional_of(b, y.ty);
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected, bound);
    } else {
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected, bound);
        const open = !is_err(x.ty) and (x.ty.is_untyped() or x.ty.data == .noreturn);
        if (expected == null and !open and other.data == .null_lit) expected = optional_of(b, x.ty);
        if (other.data in .{ .if_expr, .switch_expr } and (expected == null or soft)) b.only_hint = other;
        y = if_branch(
            b, cond, false, other, i.else_capture, err, ebk, if (expected) |t| t else if (open) null else x.ty,
            bound
        );
    }
    if (expected == null) expected = peer_type(b, x.ty, y.ty)
    else if (soft and has_null) { // 另一支和前一支的类型合成以后再包成可选，null 照它重来
        const v = if (i.then.data == .null_lit) y else x;
        const t = optional_of(b, peer_type(b, hint.!, v.ty) ?? hint.!);
        if (t != expected) {
            if (i.then.data == .null_lit) x = check(b, i.then, t) else y = check(b, other, t);
        }
        expected = t;
    } else if (soft) {
        for v in [_]*hir.Expr{ x, y } { expected = peer_type(b, expected.!, v.ty) ?? expected; }
    }
    if (expected) |t| {
        x = coerce(b, x, t);
        y = coerce(b, y, t);
    } else if (!unify(b, &x, &y, n.span)) {
        return error_expr(b, n.span);
    }
    if (b.in_hole
            and x.ty.is_untyped()
            and y.ty.is_untyped()
            and !(i.then.data == .char_lit and other.data == .char_lit)) {
        const t = if (x.ty.data == .untyped_int) b.tt().int_t(64, true, false) else b.tt().f64_t();
        x = coerce(b, x, t);
        y = coerce(b, y, t);
    }
    const ty = if (x.ty.data == .noreturn) y.ty else x.ty;
    if (ty.is_untyped()) {
        const chars = i.then.data == .char_lit and other.data == .char_lit;
        const how = if (chars) ": a character is a number here; for text write \"x\", with double quotes" else "";
        rep(b, "S006", n.span, $"both branches are literals; the 'if' needs a type to land on{how}");
        if (char_text(b, n)) |new| b.x.c.guess("write them as text, with double quotes", b.at(n.span), new);
        return error_expr(b, n.span);
    }
    if (tb.stmts.items.len != 0) x = stmt_expr(b, x.ty, i.then.span, tb, x);
    if (ebk.stmts.items.len != 0) y = stmt_expr(b, y.ty, other.span, ebk, y);
    const res = mk(b, ty, n.span, .{ .if_expr = .{
        .cond = hinted(b, cond, then_hint, else_hint, i.cond.span),
        .then = x,
        .otherwise = y
    } });
    return with_pre(b, pre, res, n.span);
}

/// 几支给的值合成一个类型（if / switch 当值、lambda 的几个 return）：两种类型里装得下另一种的那个，或者两种都装得下的——
/// ?T 和 T 是 ?T，[]T 和 []const T 是 []const T，同符号的整数、小数取宽的。合不成的（字面量、distinct、不相干的）是 null
pub fn peer_type(b: *Body, x: *Type, y: *Type) ?*Type {
    if (x == y) return x;
    if (x.distinct_name != null or y.distinct_name != null) return null;
    if (x.data is .optional t) return if (y.data != .optional and peer_type(b, t, y) == t) x else null;
    if (y.data is .optional t) return if (peer_type(b, x, t) == t) y else null;
    switch (x.data) {
        .slice => |p| {
            const q = if (y.data is .slice s) s else return null;
            return if (p.elem != q.elem) null
                else b.tt().slice_z(p.elem, p.is_const or q.is_const, p.zero_end and q.zero_end);
        },
        .pointer => return if (types.can_requalify(x, y)) y else if (types.can_requalify(y, x)) x else null,
        .int => |p| {
            const q = if (y.data is .int i) i else return null;
            return if (p.is_signed != q.is_signed) null else if (p.bits >= q.bits) x else y;
        },
        .float => |p| {
            const q = if (y.data is .float f) f else return null;
            return if (q.widens_to(p)) x else if (p.widens_to(q)) y else null;
        },
        else => return null,
    }
}

// &.{ … }、.{}：自己说不出类型，要落到有类型的地方
fn needs_target(n: *ast.Node) bool {
    return switch (n.data) {
        .unary => |u| u.op == .amp and u.operand.data == .anon_init,
        .anon_init => |items| items.len == 0,
        else => false,
    };
}

// if 当值的一支：捕获绑在它自己的作用域里
fn if_branch(
    b: *Body, cond: *hir.Expr, yes: bool, node: *ast.Node, cap: ?*ast.Capture, v: ?*hir.Expr, into: *hir.Block,
    want: ?*Type, bound: []const Scoped
) *hir.Expr {
    b.push_scope();
    if (yes) b.names.append_slice(b.al(), bound);
    b.assume_choice(cond, yes);
    if (cap != null) bind_capture(b, cap, v, into);
    const e = check(b, node, want);
    b.pop_scope();
    return e;
}

// 包成可选（已经是可选的、走不到末尾的、没落地的照旧）
pub fn optional_of(b: *Body, t: *Type) *Type {
    if (is_err(t) or t.data == .noreturn or t.is_untyped() or t.data == .optional) return t;
    return b.tt().optional(t);
}

pub fn n_text(b: *Body, s: ast.Span) []const u8 {
    const text = b.x.c.src().text;
    if (s.begin > s.end or s.end > text.len) return ""; // 位置不在这个文件里（合成出来的代码）：给空文本，不去读界外
    return text[s.begin..s.end];
}

// a < b 改写成调方法：a + between + b + after（a.compare(b) < 0、xs.eql(ys)、a[0..].eql(b[0..])）；!= 前面加 !
fn rewrite_comparison(b: *Body, n: *ast.Node, bin: ast.Binary, between: []const u8, after: []const u8) void {
    if (!is_operand(bin.lhs)) return;
    const cx = b.x.c;
    const not = if (cx.span_text(b.at(bin.op_span)) == "!=") "!" else "";
    const text = fmt.alloc_print(
        b.al(),
        $"{not}{cx.span_text(b.at(bin.lhs.span))}{between}{cx.span_text(b.at(bin.rhs.span))}{after}"
    );
    cx.fix(fmt.alloc_print(b.al(), $"write '{text}'"), b.at(n.span), text);
}

// 后面能直接接 .方法、[…] 的写法
fn is_operand(n: *const ast.Node) bool {
    return n.data in .{ .ident, .field, .index, .call, .string_lit, .slice };
}

fn cmp_operator_text(c: hir.CmpOp) []const u8 {
    return switch (c) {
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
    };
}

fn cmp_operator_name(c: hir.CmpOp) []const u8 {
    return switch (c) {
        .eq => "operator==",
        .ne => "operator!=",
        .lt => "operator<",
        .le => "operator<=",
        .gt => "operator>",
        .ge => "operator>=",
    };
}

fn unary(b: *Body, n: *ast.Node, u: ast.Unary, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    switch (u.op) {
        .bang => {
            const v = check(b, u.operand, if (expected != null and expected.data == .vector) expected else tt.bool_t);
            if (v.data == .type_value)
                return type_value(b, error_union_of(b.ctx(), v.data.type_value, u.operand.span), n.span);
            if (v.ty.data == .vector and v.ty.data.vector.elem.data == .bool_)
                return mk(b, v.ty, n.span, .{ .unary = .{ .op = .not, .operand = v } }); // 掩码取反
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
                    return mk(b, e.ty, n.span, .{ .unary = .{
                        .op = if (u.op == .minus) .neg else .neg_wrap,
                        .operand = e
                    } });
                }
                rep(b, "S002", n.span, $"can't negate {tname(b, e.ty)}");
                return error_expr(b, n.span);
            }
            if (op_type(e.ty, &.{"operator-"})) |t| {
                if (u.op == .minus) return op_unary(b, "operator-", t, e, n.span);
            }
            if (is_err(e.ty)) return e;
            if (e.data == .float_bits) { // f80 / f128 里 f64 装不下的常量（编译期求值算不了）：翻符号位，还是常量
                const sign: u128 = if (e.ty.data.float == .f80) 1 << 79 else 1 << 127;
                return mk(b, e.ty, n.span, .{ .float_bits = e.data.float_bits ^ sign });
            }
            if (e.ty.is_int() and e.ty.data.int.is_signed or e.ty.is_float()) {
                return mk(b, e.ty, n.span, .{ .unary = .{
                    .op = if (u.op == .minus) .neg else .neg_wrap,
                    .operand = e
                } });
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
                if (expected != null and expected.is_int()) {
                    e = coerce(b, e, expected);
                } else if (e.data == .int) { // 没定类型的常量（同 Go 的 ^x）：按无限位的补码取反，~5 是 -6；落到哪个类型上再查装不装得下
                    return mk(b, e.ty, n.span, .{ .int = -e.data.int - 1 });
                } else {
                    rep(b, "S006", n.span, $"give the operand of '~' a type: '~(x as u32)'");
                    return error_expr(b, n.span);
                }
            }
            if (e.ty.data == .vector and e.ty.data.vector.elem.is_int())
                return mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
            if (op_type(e.ty, &.{"operator~"})) |t| return op_unary(b, "operator~", t, e, n.span);
            if (flags_enum(e.ty)) { // ~a：只留定义了的位
                const inv = mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
                return mk(b, e.ty, n.span, .{ .binary = .{
                    .op = .band,
                    .lhs = inv,
                    .rhs = mk(b, e.ty, n.span, .{ .int = e.ty.data.enum_.all_bits() })
                } });
            }
            if (!e.ty.is_int()) {
                if (!is_err(e.ty)) rep(b, "S002", n.span, $"'~' needs an integer, found {tname(b, e.ty)}");
                return error_expr(b, n.span);
            }
            return mk(b, e.ty, n.span, .{ .unary = .{ .op = .bnot, .operand = e } });
        },
        .amp => { // &x：取地址
            if (u.operand.data == .anon_init) {
                // &.{} / &.{ 1, 2 }：常量的切片；要的是 ?[]T、![]T 时照里面的切片做（外面那层由调用方的 coerce 包上）
                var want = expected;
                if (want != null and want.data == .error_union) want = want.data.error_union.payload;
                if (want != null and want.data == .optional) want = want.data.optional;
                if (want != null and want.data == .slice) return slice_literal(b, u.operand, want, n.span);
                if (want != null and want.data == .pointer and !want.data.pointer.many)
                    return pointer_literal(b, u.operand, want, n.span);
                // 这里没有要的类型（泛型的参数 joins: *const $J）：字面量照它自己的类型（没写类型的结构体 / 元组）放成
                // 栈上的临时值、取它的地址（*const，同 &T{ … }：活到所在的块结束）
                if (want == null and b.func != null) {
                    const v = check(b, u.operand, null);
                    if (is_err(v.ty)) return v;
                    if (!v.ty.is_untyped() and !types.comptime_only(v.ty))
                        return temporary_addr(b, v, true, u.operand.span, n.span);
                }
                if (want != null and want.data == .struct_) { // run(io, a, &.{ "git" })：要的是个结构体
                    rep(
                        b, "S002", n.span,
                        $"expected {tname(b, want)}, found '&.{{ … }}': a struct's fields are given by name, '.{{ .{first_needed(want)} = … }}'"
                    );
                } else if (want == null or !is_err(want)) rep(
                    b, "S006", u.operand.span,
                    $"'&.{{ … }}' needs to know what it points at: pass it where a '*T' or a slice is expected, or write '&T{{ … }}'"
                );
                return error_expr(b, n.span);
            }
            if (u.operand.data == .typed_init) return typed_literal_addr(b, u.operand, n.span); // &T{ … }：栈上的临时值
            // &x 取的是变量自己的地址：x 是判过不空的可空值时也按它声明的类型（*?T），不按收窄以后的读法
            // （要里面那个值的地址写 &x.!）。给 C 传 &handle 就是这样：C 那边的参数是指向可空指针的指针
            // &x.!、&b.inner.!：要的是里面那个值的地址，这里的 .! 去不得（去了就成了可空值自己的地址）：判过空也不报“多余”
            if (u.operand.data is .binary bin) if (bin.op == .question2) { // &(x ?? return)：指着 x 里面的值，不是拷贝
                var pointed = false;
                const p = coalesce(b, u.operand, bin, &pointed);
                if (pointed or is_err(p.ty)) return p;
                if (p.ty.is_untyped() or types.comptime_only(p.ty)) return p;
                return temporary_addr(b, p, true, u.operand.span, n.span);
            };
            const direct = b.addr_of_unwrap;
            b.addr_of_unwrap = u.operand.data == .unwrap_error;
            const e = check_optional(b, u.operand);
            b.addr_of_unwrap = direct;
            if (is_err(e.ty)) return e;
            if (e.data == .local and e.data.local.comptime_init) {
                // const x = comptime …：它的地址是一份常量的地址（私有的常量全局），函数返回以后还在——编译期算出来的表这样交出去。
                // 只认明写了 comptime 的（const x: u32 = 1; return &x; 照旧是 S031）；每处 &x 各是一份，不保证是同一个地址
                if (b.const_inits.get(e.data.local)) |v| {
                    e.data.local.used = true;
                    return static_addr(b, v, n.span);
                }
            }
            if (unaligned_place(e)) {
                rep(
                    b, "S016", n.span,
                    $"can't take the address of a field of a '@layout(.packed)' struct: it may be unaligned"
                );
                return error_expr(b, n.span);
            }
            if (b.bit_fields.get(e)) |bf| { // 位字段、一位没有地址
                const what = if (bf.is_flag) "a flag" else "a bit field of a packed struct";
                rep(b, "S016", n.span, $"can't take the address of {what}: it's a few bits of an integer");
                return error_expr(b, n.span);
            }
            if (!is_place(e)) {
                // &(xs ++ ys)：编译时拼好的数组，和 &.{ … } 一样指着一份只读的
                if (u.operand.data is .binary bin and bin.op == .plus_plus and is_constant(e))
                    return static_addr(b, e, n.span);
                if (b.func != null and computed(u.operand) and !e.ty.is_untyped() and !types.comptime_only(e.ty))
                    return temporary_addr(b, e, true, u.operand.span, n.span); // &f(x)：放进临时值，只读
                const fn_like = e.ty.data == .function
                    or e.ty.data == .closure
                    or e.ty.data == .pointer and e.ty.data.pointer.elem.data == .function;
                if (fn_like) { // C 的写法：回调传 &f
                    rep(b, "S016", n.span, $"a function is already a value: write its name without the '&'");
                    b.x.c.fix("remove the '&'", b.at(.{ .begin = n.span.begin, .end = u.operand.span.begin }), "");
                    return error_expr(b, n.span);
                }
                rep(
                    b, "S016", u.operand.span,
                    $"can't take the address of this value: only of variables, fields and elements, or of what a call gives"
                );
                return error_expr(b, n.span);
            }
            if (e.data == .local) e.data.local.used = true;
            return mk(
                b,
                tt.pointer_of(.{
                    .elem = e.ty,
                    .is_const = !is_mutable(e),
                    .many = false,
                    .zero_end = false,
                    .is_volatile = hir.is_volatile(e)
                }),
                n.span,
                .{ .addr_of = e }
            );
        },
        .caret => { // ^n 只在下标、切片的一头
            rep(
                b, "S002", n.span,
                $"'^n' counts from the end: it only goes in an index or a slice bound ('xs[^1]', 'xs[1..^1]')"
            );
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
    if (b.func == null and b.computing and sl.is_const) { // comptime [_]T{ .{ .xs = &.{ f(1) } } }：元素先算出来
        const done = ct_eval(b, arr, b.at(lit.span), false) ?? return error_expr(b, at);
        return mk(b, slice_t, at, .{ .const_slice = done });
    }
    if (b.func == null) {
        // 元素都是常量、落在可改的 []T 上：缺的不是常量，是装它们的数组（[]const T 的放只读数据，可改的没处放）
        const msg = if (calls_function(arr)) "a global's '&.{ … }' needs constant elements: to run a function when compiling write 'comptime f(…)'"
            else if (is_constant(arr)) "a global's '&.{ … }' can't land on a slice whose items can be changed ('[]T'): nothing holds them; declare the array ('var items = [_]T{ … };') and slice it, or make the slice '[]const T'"
            else "a global's '&.{ … }' needs constant elements";
        rep(b, "S016", lit.span, $"{msg}");
        return error_expr(b, at);
    }
    const pre = new_block(b, at);
    const elems = hidden_local(b, "__elems", arr.ty, lit.span);
    elems.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, lit.span, elems, arr));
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
        rep(
            b, "S016", lit.span,
            $"a global can't point at a temporary: declare the value ('const x: T = .{{ … }};') and use '&x'"
        );
        return error_expr(b, at);
    }
    const pre = new_block(b, at);
    const tmp = hidden_local(b, "__lit", p.elem, lit.span);
    tmp.is_mut = !p.is_const;
    pre.stmts.push(b.al(), var_stmt(b, lit.span, tmp, v));
    const addr = mk(b, tt.pointer(p.elem, p.is_const, false, false), at, .{ .addr_of = local_ref(b, tmp, at) });
    return stmt_expr(b, addr.ty, at, pre, addr);
}

// &T{ … }：同 &.{ … } 落在 *T 上（pointer_literal），类型写在字面量上：在函数的栈上放一个临时值、取它的地址（*T，能落到 *const T）
fn typed_literal_addr(b: *Body, lit: *ast.Node, at: ast.Span) *hir.Expr {
    const v = check(b, lit, null);
    if (is_err(v.ty)) return v;
    if (b.func == null) {
        rep(
            b, "S016", lit.span,
            $"a global can't point at a temporary: declare the value ('const x = T{{ … }};') and use '&x'"
        );
        return error_expr(b, at);
    }
    return temporary_addr(b, v, false, lit.span, at);
}

// 在函数的栈上放一个临时值、取它的地址（活到所在的块结束）；read_only 给 *const T
// 常量 v 的地址：放进只有一个元素的常量数组（生成时是一个私有的常量全局），指针指着它（同编译期算出来的 *const T）
fn static_addr(b: *Body, v: *hir.Expr, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const es = mem.alloc(b.al(), *hir.Expr, 1);
    es[0] = v;
    const arr = mk(b, tt.array(v.ty, 1), at, .{ .array_init = es });
    const cs = mk(b, tt.slice(v.ty, true), at, .{ .const_slice = arr });
    const many = mk(b, tt.pointer(v.ty, true, true, false), at, .{ .cast = .{ .kind = .slice_ptr, .value = cs } });
    return mk(b, tt.pointer(v.ty, true, false, false), at, .{ .cast = .{ .kind = .ptr_cast, .value = many } });
}

pub fn temporary_addr(b: *Body, v: *hir.Expr, read_only: bool, span: ast.Span, at: ast.Span) *hir.Expr {
    const pre = new_block(b, at);
    const tmp = hidden_local(b, "__lit", v.ty, span);
    tmp.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, span, tmp, v));
    const addr = mk(b, b.tt().pointer(v.ty, read_only, false, false), at, .{ .addr_of = local_ref(b, tmp, at) });
    return stmt_expr(b, addr.ty, at, pre, addr);
}

// 算出来的值（调用、try、??、两支的 if……）能取临时的地址；字面量、切片不行：多半是写错了（xs[a..b] 本来就是切片，不用 &）
fn computed(n: *const ast.Node) bool {
    return switch (n.data) {
        .call, .try_expr, .catch_expr, .if_expr, .switch_expr, .as_expr, .unwrap_error => true,
        .field => |f| computed(f.base),
        .binary => |x| x.op == .question2 or computed(x.lhs) or computed(x.rhs),
        else => false,
    };
}

// 写法上是字面量（数、.{ … }、取负的、两支都是字面量的 if / switch）
fn literal_like(n: *ast.Node) bool {
    switch (n.data) {
        .int_lit, .float_lit, .char_lit, .anon_init => return true,
        .unary => |u| return literal_like(u.operand),
        .if_expr => |i| return i.otherwise != null and literal_like(i.then) and literal_like(i.otherwise),
        .switch_expr => |sw| {
            for p in sw.prongs {
                if (p.body == null or !literal_like(p.body)) return false;
            }
            return true;
        },
        else => return false,
    }
}

// 里面有没有这样的 if / switch：分支带着自己的类型（不全是字面量）
fn typed_branches(n: *ast.Node) bool {
    return switch (n.data) {
        .if_expr, .switch_expr => !literal_like(n),
        .unary => |u| typed_branches(u.operand),
        .binary => |x| typed_branches(x.lhs) or typed_branches(x.rhs),
        else => false,
    };
}

fn as_expr(b: *Body, n: *ast.Node, a: ast.AsExpr) *hir.Expr {
    return convert(b, n.span, a.value, resolve_type(b.ctx(), a.ty));
}

/// value 转换成 to（value as to）；span 是整个表达式
pub fn convert(b: *Body, span: ast.Span, value: *ast.Node, to: *Type) *hir.Expr {
    // 数和向量：目标类型当期望，字面量落在它上（1 as u64、(if (c) 1 else 0) as i64）；
    // 但 if / switch 的分支不全是字面量时不传：期望会变成对分支的要求（(if (e < 0) -e else e) as u64 的两边是 i32）；
    // 夹在算式里的也算（((if (c) x else y * 2) * 255 + 0.5) as u8）
    const numeric = to.is_numeric() or to.data == .vector;
    const hinted = value.data == .anon_init or value.data == .enum_lit or value.data == .null_lit; // .{ .int = 5 } as Value、null as ?T
    if (hinted and !is_err(to)) return coerce(b, check(b, value, to), to);
    const e = check(b, value, if (numeric and !typed_branches(value)) to else null);
    const from = e.ty;
    if (is_err(to) or is_err(from)) return error_expr(b, span);
    if (from == to) return e;
    if (to.data == .interface_) return make_iface(b, e, to, span, n_text(b, value.span)); // &x as Shape
    if (to.is_fixed() or from.is_fixed()) return fixed_cast(b, e, to, span);
    if (to.is_decimal() or from.is_decimal()) return decimal_cast(b, e, to, span);
    if (from.data == .vector or to.data == .vector) return vector_cast(b, e, to, span);
    var e2 = e;
    var from2 = from;
    if (packed_struct(from)) { // f as u8：整个当整数
        e2 = to_bits(b, e, b.tt().int_t(from.data.struct_.backing.!.data.int.bits, false, false));
        from2 = e2.ty;
        if (from2 == to) return e2;
        if (!to.is_int()) {
            rep(b, "S002", span, $"a packed struct converts to an integer, not {tname(b, to)}");
            return error_expr(b, span);
        }
        return mk(b, to, span, .{ .cast = .{ .kind = .int_resize, .value = e2, .checked = !int_widens(from2, to) } });
    }
    if (packed_struct(to)) { // x as Flags
        if (!from.is_int() and from.data != .untyped_int) {
            rep(b, "S002", span, $"a packed struct converts from an integer, not {tname(b, from)}");
            return error_expr(b, span);
        }
        const w = b.tt().int_t(to.data.struct_.backing.!.data.int.bits, false, false);
        const x = if (from == w) e
            else if (from.data == .untyped_int) coerce(b, e, w)
            else mk(b, w, span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = true } });
        return mk(b, to, span, .{ .cast = .{ .kind = .reinterpret, .value = x } });
    }
    if (from.data == .untyped_float and to.is_int()) { // 浮点常量转整数：编译期向 0 取整（同运行时的 fptosi），装不下报 S007
        const v = rat_of(b, e).trunc().to(i512);
        if (v == null) {
            rep(b, "S007", span, $"the constant doesn't fit in {tname(b, to)}");
            return error_expr(b, span);
        }
        return coerce(b, mk(b, b.tt().untyped_int_t, span, .{ .int = v }), to);
    }
    if (to.data == .enum_ and (from.is_int() or from.data == .untyped_int)) { // 整数 → 枚举：常量在编译期查是不是一个成员的值，别的 debug 档查
        const et = to.data.enum_;
        if (const_int(e)) |v| {
            if (et.takes(v)) return mk(b, to, span, .{ .int = v });
            rep(b, "S007", value.span, $"{v} is not a value of {et.named.display}");
            return error_expr(b, span);
        }
        return mk(b, to, span, .{ .cast = .{ .kind = .int_to_enum, .value = e, .checked = true } });
    }
    if (from.data == .enum_ and to.is_int()) {
        return mk(b, to, span, .{ .cast = .{
            .kind = .int_resize,
            .value = e,
            .checked = !int_widens(from.data.enum_.tag.!, to)
        } });
    }
    if (from.is_untyped()) return coerce(b, e, to);
    if (from.is_int() and to.is_int())
        return mk(b, to, span, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(from, to) } });
    if (from.is_int() and to.is_float()) return mk(b, to, span, .{ .cast = .{ .kind = .int_to_float, .value = e } });
    if (from.is_float() and to.is_int()) return mk(b, to, span, .{ .cast = .{ .kind = .float_to_int, .value = e } });
    if (from.is_float() and to.is_float()) {
        if (!float_resize_ok(b, from, to, b.at(span))) return error_expr(b, span);
        return mk(b, to, span, .{ .cast = .{ .kind = .float_resize, .value = e } });
    }
    if (from.data == .bool_ and to.is_int())
        return mk(b, to, span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
    if (from.data == .pointer and to.data == .pointer) {
        if (from.data.pointer.is_const and !to.data.pointer.is_const) {
            rep(b, "S002", span, $"'as' can't drop const from a pointer");
            return error_expr(b, span);
        }
        if (from.data.pointer.is_volatile and !to.data.pointer.is_volatile) {
            rep(b, "S002", span, $"'as' can't drop volatile from a pointer");
            return error_expr(b, span);
        }
        return mk(b, to, span, .{ .cast = .{ .kind = .ptr_cast, .value = e } });
    }
    if (from.data == .slice and to.data == .slice) {
        const fs = from.data.slice;
        const ts = to.data.slice;
        if (ts.elem == fs.elem and (ts.is_const or !fs.is_const))
            return mk(b, to, span, .{ .cast = .{ .kind = .slice_to_const, .value = e } });
    }
    // s.ptr as usize；没人用的泛型里 T 是猜的（正好猜成整数），不算
    if (from.data == .pointer and to.is_int() and !b.x.c.w.guessing) {
        rep(b, "S002", span, $"an address as a number is '#int_from_ptr(p)' (a usize), not 'as'");
        const whole = fmt.alloc_print(b.al(), $"#int_from_ptr({b.x.c.span_text(b.at(value.span))})");
        fix(b, "write '#int_from_ptr(…)'", span, whole);
        return error_expr(b, span);
    }
    if (from.is_int() and to.data == .pointer and !b.x.c.w.guessing) {
        rep(b, "S002", span, $"a pointer from an address is '#ptr_from_int({tname(b, to)}, n)', not 'as'");
        return error_expr(b, span);
    }
    const c = coerce(b, e, to);
    return if (c.ty == to) c else error_expr(b, span);
}

// ---------------------------------------------------------------- 字段、下标、切片

// left join 的范围变量（?T）：查询里 o.x 就是 o?.x（取字段遇到 null 整个是 null，和 SQL 一致；用户 2026-12-20 定向 EasyQuery 看齐）
fn mark_query_nullable(b: *Body, n0: *ast.Node) void {
    var n = n0;
    var first: ?*ast.Node = null; // 最里面（最左边）的那个 .field
    while (true) {
        switch (n.data) {
            .field => |f| {
                first = n;
                n = f.base;
            },
            .call => |c| n = c.callee,
            .index => |ix| n = ix.base,
            .slice => |se| n = se.base,
            .deref, .unwrap_error => |x| n = x,
            .ident => |name| {
                const l = first ?? return;
                if (b.find_local(name)) |loc| {
                    if (loc.query_nullable) l.data.field.opt = true;
                }
                return;
            },
            else => return,
        }
    }
}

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
            .deref, .unwrap_error => |x| n = x,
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
        b.chain_base.put(b.al(), link, error_expr(b, lf.base.span)); // 报过了：链接着查、不连着报
        const r = check(b, n, null);
        b.chain_base.remove(link);
        return r;
    }
    const tmp = hidden_local(b, "__opt", o.ty, lf.base.span);
    b.chain_base.put(
        b.al(),
        link,
        mk(b, o.ty.data.optional, lf.base.span, .{ .opt_value = .{
            .opt = local_ref(b, tmp, lf.base.span),
            .checked = false
        } })
    );
    var r = check(b, n, null);
    b.chain_base.remove(link);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, lf.base.span, tmp, o));
    const has = mk(b, tt.bool_t, n.span, .{ .opt_has = local_ref(b, tmp, lf.base.span) });
    if (r.ty.data == .void_ or r.ty.data == .noreturn or is_err(r.ty)) {
        pre.stmts.push(
            b.al(),
            st(b, n.span, .{ .if_ = .{ .cond = has, .then = st(b, n.span, .{ .expr = r }), .otherwise = null } })
        );
        return stmt_expr(b, if (is_err(r.ty)) r.ty else tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    }
    if (r.ty.is_untyped()) r = coerce(b, r, if (r.ty.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t());
    const rt = if (r.ty.data == .optional) r.ty else tt.optional(r.ty);
    const some = if (r.ty == rt) r else mk(b, rt, n.span, .{ .opt_wrap = r });
    const res = mk(b, rt, n.span, .{ .if_expr = .{
        .cond = has,
        .then = some,
        .otherwise = mk(b, rt, n.span, .opt_none)
    } });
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
    if (probe) probe_wants(b.x.c, expected);
    // builtin.os。左边是局部变量的肯定不是 builtin（局部的名字不能和模块里的撞）：不去模块、同文件夹的每个文件里找一遍——
    // 取字段多半是在局部变量上取，文件多的文件夹里这一下在采样里占百分之二
    const local_base = f.base.data == .ident and b.find_local(f.base.data.ident) != null;
    if (!local_base and is_builtin_module(b.x, f.base)) {
        if (probe) probe_builtin(b.x.c, false);
        const v = builtin_member(b, name, n.span, f.name_span);
        if (b.x.c.w.opts.index != null) {
            // builtin 跳到它的 import（import builtin as b 时是 b）
            const imported = if (f.base.data == .ident) lookup(b.x.c, f.base.data.ident, b.at(f.base.span)) else null;
            index_builtin(
                b.x.c,
                b.at(f.base.span),
                builtin_detail,
                .module,
                if (imported != null) imported.span else .{}
            );
            if (!is_err(v.ty) and v.data != .type_value) {
                index_builtin(
                    b.x.c,
                    b.at(f.name_span),
                    fmt.alloc_print(b.al(), $"const builtin.{name}: {tname(b, v.ty)}  // {builtin_doc(name)}"),
                    .constant,
                    .{}
                );
            } else if (v.data == .type_value) { // const O = builtin.Os;：类型当值用
                index_builtin(
                    b.x.c, b.at(f.name_span), builtin_type_detail(b.x.c, name, v.data.type_value), .type, .{}
                );
            }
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
    // x.f 的 x 悬空了（里面存着已经结束的块里的地址）：读的是别的字段时不报
    const quiet = b.quiet_stale;
    if (f.base.data == .ident) b.quiet_stale = true;
    // 要的是这条路径上的可空值本身（check_optional：x.f == null、x.f ?? …、x.f = …）：只管最外面这一段，左边的照常缩小
    const keep = b.keep_optional;
    b.keep_optional = false;
    const base = field_base(b, n, f);
    b.keep_optional = keep;
    b.quiet_stale = quiet;
    if (base.ty.data == .meta) { // 值是类型：f.type.name（for f in #fields(T) 的字段的类型）
        const t = resolve_type(b.ctx(), f.base);
        if (is_err(t)) return error_expr(b, n.span);
        if (probe) probe_type(b.x.c, t, true);
        return type_member_value(b, t, name, n.span, f.name_span, expected);
    }
    if (probe) {
        probe_type(b.x.c, base.ty, false);
        probe_defaults(b, base.ty);
        query_probe.after_source(b, base.ty);
    }
    const got = member_of(b, base, name, n.span, f.name_span);
    if (!quiet and base.data == .local) {
        const l = base.data.local;
        const same = got.data == .field
            and got.data.field.base == base
            and got.data.field.index as i32 == l.stale_field;
        if (l.stale != null and (l.stale_field == -1 or same)) report_stale(b, l, f.base.span);
    }
    // 判过不是 null 的字段路径：读起来是里面的值（同局部变量的收窄）
    if (!keep) {
        if (b.narrowed_path(got, n.span)) |v| return v;
    }
    return got;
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

// "n = {n}"、"{s.name}"、"{x:.2}"：普通的字符串里写了 {名字}，名字又是这里的局部变量——多半忘了前面的 $（照原样打出来，不会换成值）
fn braces_without_dollar(b: *Body, n: *ast.Node, s: []const u8) void {
    if (b.own_braces) return;
    var i: usize = 0;
    while (s[i..].index_of_byte('{')) |k| {
        const from = i + k + 1;
        var end = from;
        while (end < s.len and (ascii.is_alnum(s[end]) or s[end] == '_')) end += 1;
        i = end;
        if (end == from) continue;
        const name = s[from..end];
        var close = end; // 后面还能是 .字段…、:格式
        while (close < s.len and (ascii.is_alnum(s[close]) or s[close] == '_' or s[close] == '.')) close += 1;
        if (close < s.len and s[close] == ':')
            while (close < s.len and s[close] != '}' and s[close] != ' ' and s[close] != '{') close += 1;
        const calls = s[end..].starts_with("("); // {max_speed(balls)}：到配上的右括号
        if (calls) {
            var depth: usize = 0;
            while (close < s.len) : (close += 1) {
                if (s[close] == '(') depth += 1;
                if (s[close] != ')') continue;
                depth -= 1;
                if (depth == 0) break;
            }
            close += 1;
        }
        if (close >= s.len or s[close] != '}' or s[close - 1] == '.') continue;
        var what: []const u8 = "variable";
        if (b.find_local(name)) |l| l.used = true // 补上 $ 就用到它了：不再报“没用到”（两条的改法会撞）
        else {
            const sym = lookup(b.x.c, name, b.at(n.span)) ?? continue;
            what = if (calls and sym.kind == .fn_) "function"
                else if (!calls and sym.kind == .global) "constant"
                else continue;
        }
        warn(
            b, "S118", n.span,
            $"this text has '{{{s[from..close]}}}' in it, and '{name}' is a {what} here: without a '$' in front it's printed as written (the value goes in with $\"…\")"
        );
        const at = b.at(n.span);
        if (b.x.c.span_text(at).starts_with("\""))
            b.x.c.fix("put a '$' in front", .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, "$");
        return;
    }
}

// seen.get(w) ?? 0 + 1：?? 比 + 松，1 只加在默认值上，原来有的不加。只报 0 +、0 -、1 *：单看就没意义，一定是漏了括号（数单词的都这么写）；
// life ?? 0.3 + 0.1 * slow 是真要算一个默认值
fn loose_default(b: *Body, bin: ast.Binary) void {
    const sum = if (bin.rhs.data is .binary x) x else return;
    const nothing: []const u8 = if (sum.op == .plus or sum.op == .minus) "0" else if (sum.op == .star) "1" else return;
    if (sum.lhs.data not in .{ .int_lit, .float_lit }) return;
    const between = b.x.c.span_text(b.at(.{ .begin = bin.op_span.end, .end = sum.lhs.span.begin }));
    if (between.index_of("(") != null) return; // 自己加了括号：就是要先算默认值
    const op = tok_text(sum.op);
    const zero = b.x.c.span_text(b.at(sum.lhs.span));
    if (zero != nothing and (zero.strip_suffix(".0") ?? "") != nothing) return;
    warn(
        b, "S120", bin.op_span,
        $"'??' binds looser than '{op}', so this is '… ?? ({zero} {op} …)' and a value that is there comes out unchanged: write '(… ?? {zero}) {op} …'"
    );
    const from = b.at(.{ .begin = bin.lhs.span.begin, .end = bin.lhs.span.begin });
    const to = b.at(.{ .begin = sum.lhs.span.end, .end = sum.lhs.span.end });
    b.x.c.w.fix("put the default in parentheses", &.{ .{ .span = from, .text = "(" }, .{ .span = to, .text = ")" } });
}

// 类型的位置上写着的是个枚举（不是位标志：那个能和数一起做位运算）
fn enum_cast(b: *Body, ty: *ast.Node) bool {
    if (ty.data != .ident and ty.data != .field) return false;
    const t = as_type_name(b.ctx(), ty) ?? return false;
    return t.data == .enum_ and !t.data.enum_.flags;
}

// 方法里的 this、直接写的字段名（别的语言里 this 可以省）：这里接收者是参数 self，字段经它取。是的话报一条、给 true
fn through_receiver(b: *Body, n: *ast.Node, name: []const u8) bool {
    const at = b.at(n.span);
    const has_self = b.find_local("self") != null;
    if (name == "this") {
        if (!has_self) return false;
        rep(b, "S001", n.span, "unknown name 'this': the receiver is the parameter 'self'");
        b.x.c.fix("write 'self'", at, "self");
        return true;
    }
    const t = b.x.owner ?? return false;
    if (t.data != .struct_ or t.data.struct_.field_index(name) == null) return false;
    if (has_self) {
        rep(b, "S001", n.span, $"unknown name '{name}': a field is reached through the receiver, 'self.{name}'");
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"write 'self.{name}'"),
            .{ .unit = at.unit, .begin = at.begin, .end = at.begin },
            "self."
        );
    } else {
        rep(
            b, "S001", n.span,
            $"unknown name '{name}': it's a field of {tname(b, t)}, so it belongs to a value ('p.{name}'); a function that works on one takes it as 'self: Self'"
        );
    }
    return true;
}

// 名字写在节点末尾（.name、Enum.name）时它的位置：节点比名字短（合成出来的零长度节点）就没有，别倒推出一个落在前面文本上的区间
// span 末尾写着的名字 name 的位置（.red、Color.red 的 red）；末尾不是它（合成的、内建折出来的值：#type_kind(T) 给的 .int 带着调用的位置）给 null
pub fn name_span_at_end(b: *Body, span: ast.Span, name: []const u8) ?ast.Span {
    if (span.end < span.begin + name.len as u32) return null;
    const at = ast.Span{ .begin = span.end - name.len as u32, .end = span.end };
    if (n_text(b, at) != name) return null;
    return at;
}

// v.name（字段、变体的载荷、len、ptr）：经指针的自动解引用；常量的结构体直接折成字段
// !T 的值上直接 .name：先得把错误处理掉
pub fn wrapped_error(b: *Body, t: *Type, name: []const u8) []const u8 {
    return fmt.alloc_print(
        b.al(),
        $"this is {tname(b, t)}, it may be an error: handle that first ('try', 'catch'), or write '.!.{name}' (panics on an error)"
    );
}

// 刚报了“可空的值、可能出错的值后面直接取成员”：点紧挨着名字的各带猜的改法——?. 是空就整个是空，.!. 是空（出错）就停下
pub fn offer_unwrap(b: *Body, t: *Type, name: []const u8, name_span: ast.Span) void {
    if (name_span.begin == 0) return;
    const c = b.x.c;
    if (c.span_text(b.at(.{ .begin = name_span.begin - 1, .end = name_span.begin })) != ".") return;
    const here = b.at(.{ .begin = name_span.begin - 1, .end = name_span.begin - 1 });
    if (t.data == .optional) {
        c.guess(fmt.alloc_print(b.al(), $"write '?.{name}' (null when it's empty)"), here, "?");
        c.guess(fmt.alloc_print(b.al(), $"write '.!.{name}' (panics when it's empty)"), here, ".!");
    } else {
        c.guess(fmt.alloc_print(b.al(), $"write '.!.{name}' (panics on an error)"), here, ".!");
    }
}

/// 取成员只经一层指针、而且指着的得是有字段的类型：指着切片的指针（`for *x in names` 的 x）、指着指针的指针要先写 `.*`。
/// 指着的那个有叫 name 的成员（method：方法）时说清楚、带改法，返回 true；原来是在指针上猜一个像的名字（x.len → 'count'）
pub fn through_pointer(b: *Body, t: *Type, name: []const u8, name_span: ast.Span, method: bool) bool {
    if (t.data != .pointer or t.data.pointer.many) return false;
    const e = t.data.pointer.elem;
    var has = false;
    if (e.data == .pointer and !e.data.pointer.many) {
        const to = e.data.pointer.elem;
        if (to.data == .struct_ and to.data.struct_.field_index(name) != null) has = true;
        if (to.named()) |nd| has = has or nd.methods.contains(name) or nd.generic_fns.contains(name);
    } else if (method) {
        has = builtin_method(b, e, name) != null;
    } else {
        has = e.data == .slice and (name == "len" or name == "ptr");
    }
    if (!has) return false;
    const call_it = if (method) "(…)" else "";
    rep(b, "S012", name_span, $"{tname(b, t)} is a pointer: write '.*.{name}{call_it}' to use what it points to");
    if (name_span.begin == 0) return true;
    const dot = ast.Span{ .begin = name_span.begin - 1, .end = name_span.begin };
    if (b.x.c.span_text(b.at(dot)) != ".") return true;
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"write '.*.{name}'"), b.at(.{ .begin = dot.begin, .end = dot.begin }), ".*"
    );
    return true;
}

pub fn member_of(b: *Body, base0: *hir.Expr, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    var base = base0;
    var t = base.ty;
    if (is_err(t)) {
        index_guessed_member(b, name_span, t, name, .field); // LSP 的占位实例里推不出类型的值：成员名照样着色
        return error_expr(b, span);
    }
    if (t.data == .optional) {
        rep(b, "S002", name_span, $"this is {tname(b, t)}: write '?.{name}' (null when it's empty) or '.!.{name}'");
        offer_unwrap(b, t, name, name_span);
        return error_expr(b, span);
    }
    if (t.data == .error_union) {
        rep(b, "S002", name_span, $"{wrapped_error(b, t, name)}");
        offer_unwrap(b, t, name, name_span);
        return error_expr(b, span);
    }
    if (t.data == .pointer and !t.data.pointer.many) {
        const e = t.data.pointer.elem;
        if (e.data == .struct_
                or e.data == .union_
                or e.data == .array
                or e.data == .vector
                or (e.data == .enum_ and e.data.enum_.flags)) {
            base = mk_at(b, e, base.span, .{ .deref = base }); // 经指针取字段、向量的分量：自动解引用
            t = e;
        }
    }
    if (flags_enum(t)) { // m.ctrl：读一位
        const et = t.data.enum_;
        const i = et.member_index(name);
        if (i == null) {
            var names = List(u8).init(b.al());
            defer names.deinit();
            for m, k in et.members.items, [0..) {
                if (k != 0) names.append_slice(", ");
                names.append_slice(m.name);
            }
            rep(b, "S012", name_span, $"{et.named.display} has no field \'{name}' (its flags: {names.items})");
            return error_expr(b, span);
        }
        return bit_read(b, base, b.tt().bool_t, #ctz(et.members.items[i].value as u128) as u32, true, span);
    }
    if (t.named() != null) named_ready(b.x.c.w, t); // 编译期求值在声明还没全解析完时就查函数体：用到的类型先解析完（字段才都在）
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
                method_as_field(b, &ut.named, name, name_span);
            } else {
                spelling.no_variant(b, name_span, t, name);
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
                if (base.data == .struct_init and is_constant(base) and i < base.data.struct_init.len)
                    return base.data.struct_init[i]; // f.name：编译期就知道
                return mk(b, si.fields.items[i].ty, span, .{ .field = .{ .base, .index = i as u32 } });
            }
            if (si.named.methods.contains(name) or si.named.generic_fns.contains(name)) {
                method_as_field(b, &si.named, name, name_span);
            } else if (name == "len" and elements_field(t) != null) { // args.len → args.list.len
                const in = elements_field(t).!;
                rep(
                    b, "S012", name_span,
                    $"{si.named.display} has no field 'len': its elements are in '.{in}', write '.{in}.len'"
                );
                fix(b, fmt.alloc_print(b.al(), $"write '.{in}.len'"), name_span, fmt.alloc_print(b.al(), $"{in}.len"));
            } else if (entry_pointer(b, t, name, name_span)) { // e.value_ptr.*
            } else if (spelling.on_iterator(t, name)) |how| { // line.split(",").len
                rep(b, "S012", name_span, $"{si.named.display} has no field '{name}': {how}");
            } else {
                spelling.no_member(b, "S012", name_span, $"{tname(b, t)} has no field \'{name}'", t, name, false);
                index_guessed_member(b, name_span, t, name, .field);
            }
            return error_expr(b, span);
        },
        .gpu_buffer => { // 缓冲没有字段（syntax.md 第 19.2 节）：长度 LLVM 23 的 SPIR-V 后端还取不到（不出 OpArrayLength），当参数传
            if (name == "len") {
                rep(
                    b, "S012", name_span,
                    $"a GPU buffer's length isn't available yet (LLVM's SPIR-V backend doesn't emit OpArrayLength): pass the count as a parameter"
                );
            } else {
                rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'");
            }
            return error_expr(b, span);
        },
        .slice, .array => {
            if (name == "len") {
                index_builtin(b.x.c, b.at(name_span), "len: usize", .field, .{});
                if (t.data == .array and static_array_base(base))
                    return mk(b, b.tt().usize_t(), span, .{ .int = t.data.array.len as i512 });
                if (base.data == .str) return mk(b, b.tt().usize_t(), span, .{ .int = base.data.str.len as i512 });
                return mk(b, b.tt().usize_t(), span, .{ .len = base });
            }
            if (t.data == .slice and name == "ptr") { // s.ptr：[*]T（[*]const T）；[:0]T 的是 [*:0]T
                const sl = t.data.slice;
                if (b.x.c.w.opts.index != null)
                    index_builtin(
                        b.x.c,
                        b.at(name_span),
                        fmt.alloc_print(b.al(), $"ptr: [*]{tname(b, sl.elem)}"),
                        .field,
                        .{}
                    );
                return mk(b, b.tt().pointer(sl.elem, sl.is_const, true, sl.zero_end), span, .{ .cast = .{
                    .kind = .slice_ptr,
                    .value = base
                } });
            }
            rep(
                b, "S012", name_span,
                $"{tname(b, t)} has no field '{name}' (slices have 'len' and 'ptr', arrays have 'len')"
            );
            return error_expr(b, span);
        },
        .vector => |v| {
            if (v.rows == 0) {
                if (swizzle(b, base, t, name, name_span, span)) |sw| return sw;
            }
        },
        else => {},
    }
    if (spelling.on_iterator(t, name)) |how| {
        rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}': {how}");
    } else if (!through_pointer(b, t, name, name_span, false))
        spelling.no_member(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'", t, name, false);
    index_guessed_member(b, name_span, t, name, .field);
    return error_expr(b, span);
}

// Zig 的 entry.value_ptr.*、entry.key_ptr.*（映射的一项）：这里一项里就是键和值自己。是的话报了、给 true
fn entry_pointer(b: *Body, t: *Type, name: []const u8, name_span: ast.Span) bool {
    if (name not in .{ "value_ptr", "key_ptr" }) return false;
    const own = name[0 .. name.len - "_ptr".len];
    if (t.data.struct_.field_index(own) == null) return false;
    rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}': the item holds the {own} itself, 'e.{own}'");
    const at = b.at(name_span);
    const text = b.x.c.w.prog.units.items[at.unit].text[at.end..];
    const rest = (text.strip_prefix(".*") ?? return true).trim_start();
    const writes = rest.len > 1
        and (rest[0] == '=' and rest[1] != '=' or rest[1] == '=' and rest[0] not in .{ '=', '!', '<', '>' });
    if (!writes) // 要写进去的（value_ptr.* = 1）改了也写不到表里
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"write '{own}'"), .{ .unit = at.unit, .begin = at.begin, .end = at.end + 2 }, own
        );
    return true;
}

// builtin.os 这些：编译这个程序的目标和设置
fn builtin_member(b: *Body, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    const tt = b.tt();
    const opts = b.x.c.w.opts;
    if (name == "arch") return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = opts.target.arch_name() });
    if (name == "libc")
        return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = if (opts.nocrt) "none" else opts.target.libc_name() });
    if (name == "endian")
        return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = if (opts.target.big_endian()) "big" else "little" });
    if (name == "os")
        return mk(b, tt.os_t(), span, .{ .int = switch (opts.target.os) {
            .windows => 0,
            .linux => 1,
            .macos => 2,
            .android => 3,
            .wasi => 4,
            .vulkan => 5,
            .amdhsa => 6,
            .webgpu => 7,
            .none => 8
        } });
    if (name == "mode") return mk(b, tt.mode_t(), span, .{ .int = if (opts.release) 1 else 0 });
    if (name == "is_test") return mk(b, tt.bool_t, span, .{ .bool_ = opts.tests });
    if (name == "sanitize") return mk(b, tt.sanitize_t(), span, .{ .int = opts.sanitize });
    if (name == "profile") return mk(b, tt.bool_t, span, .{ .bool_ = opts.profile });
    if (name == "hot") return mk(b, tt.bool_t, span, .{ .bool_ = opts.hot });
    if (name == "counters") return mk(b, tt.bool_t, span, .{ .bool_ = opts.counters });
    if (name == "Src") return type_value(b, tt.src_t(), span);
    if (name == "Os") return type_value(b, tt.os_t(), span);
    if (name == "Mode") return type_value(b, tt.mode_t(), span);
    if (name == "Sanitize") return type_value(b, tt.sanitize_t(), span);
    rep(
        b, "S012", name_span,
        $"builtin has no '{name}' (it has {builtin_names(b.al(), false)} and the types {builtin_names(b.al(), true)})"
    );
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
        spelling.no_variant(b, span, t, name);
        return error_expr(b, span);
    }
    deprecated_use(b.x.c, et.members.items[i].deprecated, name, b.at(span));
    if (name_span_at_end(b, span, name)) |at| member_use(b, at, t, name, false);
    return mk(b, t, span, .{ .int = et.members.items[i].value as i512 });
}

// Shape.none、.none：联合里没有载荷的变体
fn union_void(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const ut = t.data.union_;
    const i = ut.variant_index(name);
    if (i == null) {
        spelling.no_variant(b, span, t, name);
        return error_expr(b, span);
    }
    if (name_span_at_end(b, span, name)) |at| member_use(b, at, t, name, false);
    const pt = ut.variants.items[i].payload;
    if (pt.data != .void_) {
        rep(b, "S002", span, $"'.{name}' carries {tname(b, pt)}: write '{ut.named.display}{{ .{name} = … }}'");
        return error_expr(b, span);
    }
    return mk(b, t, span, .{ .union_init = .{ .variant = i as u32, .payload = null } });
}

fn index(b: *Body, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    var base = check(b, ix.base, null);
    if (is_err(base.ty)) {
        if (b.x.c.w.opts.index != null) { // LSP：下标里的名字照样试查（out[i] 的 out 推不出类型时 i 也要着色）
            shadow_expr(b, ix.index);
            for m in ix.more { shadow_expr(b, m); }
        }
        return base;
    }
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.data == .vector or e.named() != null)
            base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.data == .vector) return vector_index(b, base, n, ix); // v[i]、m[r, c]
    if (t.named() != null) return op_index(b, t, base, n, ix); // operator[]
    if (ix.more.len != 0) {
        rep(b, "S002", ix.more[0].span, $"only types with 'operator[]' take several indices");
        return error_expr(b, n.span);
    }
    // xs[-1]（Python）：从后面数写 ^
    if (ix.index.data == .unary and ix.index.data.unary.op == .minus and ix.index.data.unary.operand.data == .int_lit) {
        const back = ix.index.data.unary.operand.data.int_lit;
        rep(
            b, "S002", ix.index.span,
            $"an index counts from the front; from the back it's written with '^' ('xs[^1]' is the last one)"
        );
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"write '^{back}'"), b.at(ix.index.span), fmt.alloc_print(b.al(), $"^{back}")
        );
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
// xs[0..4]、xs[i..][0..4]：长度编译期就知道的切片有多长；不知道是 null
fn fixed_slice(e: *hir.Expr) ?u64 {
    if (e.data is .str text) return text.len; // "BM".*
    if (e.ty.data != .slice or e.data != .slice) return null;
    const lo = hir.const_int(e.data.slice.lo) ?? return null;
    const hi = hir.const_int(e.data.slice.hi ?? return null) ?? return null;
    return if (hi < lo) null else (hi - lo) as u64;
}

// xs[0..4].*：拷出来当数组（2026-12-26 自己定的，同 Zig）；切的时候照常查界
fn array_from(b: *Body, s: *hir.Expr, len: u64, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const st = s.ty.data.slice;
    const first = mk(b, tt.pointer(st.elem, st.is_const, true, false), at, .{ .cast = .{
        .kind = .slice_ptr,
        .value = s
    } });
    const arr = tt.array(st.elem, len);
    const whole = mk(b, tt.pointer(arr, st.is_const, false, false), at, .{ .cast = .{
        .kind = .ptr_cast,
        .value = first
    } });
    return mk(b, arr, at, .{ .deref = whole });
}

fn slice_expr(b: *Body, n: *ast.Node, se: ast.SliceExpr) *hir.Expr {
    var base = check(b, se.base, null);
    if (is_err(base.ty)) {
        if (b.x.c.w.opts.index != null) { // LSP：两头里的名字照样试查（同下标）
            shadow_expr(b, se.lo);
            if (se.hi) |h| shadow_expr(b, h);
        }
        return base;
    }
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
    if (is_err(lo.ty) or (hi != null and is_err(hi.ty))) return error_expr(b, n.span);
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
        // 一个名字、字段直接接上（负的在 debug 档停下）；式子要套括号、多半想的是别的写法，只猜
        const text = b.x.c.span_text(b.at(n.span));
        if (n.data == .ident or n.data == .field)
            fix(b, "convert it with 'as usize'", .{ .begin = n.span.end, .end = n.span.end }, " as usize")
        else if (n.data == .binary)
            b.x.c.guess("convert it with 'as usize'", b.at(n.span), fmt.alloc_print(b.al(), $"({text}) as usize"));
        return error_expr(b, n.span);
    }
    return coerce(b, e, b.tt().usize_t());
}

// 下标、切片的一头；^n 从末尾数：长度 - n（切片有副作用的先存进 pre 里的隐藏变量，只算一次）
fn index_bound(b: *Body, n: *ast.Node, base: **hir.Expr, pre: *hir.Block) *hir.Expr {
    if (n.data is .unary u) if (u.op == .minus and u.operand.data is .int_lit k) { // s[1..-1]：Python 里从末尾数的
        rep(b, "S007", n.span, $"an index can't be negative: counting from the end is '^{k}'");
        fix(b, fmt.alloc_print(b.al(), $"write '^{k}'"), n.span, fmt.alloc_print(b.al(), $"^{k}"));
        return error_expr(b, n.span);
    };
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
                pre.stmts.push(b.al(), var_stmt(b, n.span, h, base.*));
                base.* = local_ref(b, h, n.span);
            }
            len = mk(b, tt.usize_t(), n.span, .{ .len = base.* });
        },
        else => {
            rep(
                b, "S002", n.span,
                $"'^n' counts from the end, so it needs a length: it works on arrays and slices, not {tname(b, t)}"
            );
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
    return mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .sub, .lhs = len, .rhs = k, .from_end = true } });
}

// pre 里有语句时套成语句表达式
pub fn with_pre(b: *Body, pre: *hir.Block, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (pre.stmts.items.len == 0) return e;
    return stmt_expr(b, e.ty, span, pre, e);
}

// ---------------------------------------------------------------- 落地和统一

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
    if (v != null and v - v != 0) { // 无穷
        const p = k.precision() as i32;
        const emax: i32 = (1 << ((k.exponent_bits() - 1) as u5)) - 1;
        const largest = if (k.fits_f64()) (2.0 - types.pow2(1 - p)) * types.pow2(emax) else 0;
        const hint = if (largest > 0) fmt.alloc_print(b.al(), $" (its largest value is {largest})") else "";
        b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant doesn't fit in {tname(b, to)}{hint}"));
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (v != null) return mk_at(b, to, e.span, .{ .float = v });
    return mk_at(b, to, e.span, .{ .float_bits = bits });
}

// 结构体里第一个一定要给的字段（没有默认值的）；都有默认值就是第一个
fn first_needed(t: *const Type) []const u8 {
    const fields = t.data.struct_.fields.items;
    for *f in fields { if (f.default == null and f.late == 0) return f.name; }
    return if (fields.len == 0) "x" else fields[0].name;
}

// t 上从数造出一个来的函数：.from_ms(…)、.from_secs(…)；没有是空的
fn made_from(b: *Body, t: *Type) []const u8 {
    const nd = t.named() ?? return "";
    var names: RawList([]const u8) = .{};
    defer names.deinit(b.al());
    for e in nd.methods {
        if (e.key.starts_with("from_") and !ast.receives(e.value.decl, nd.display)) names.push(b.al(), e.key);
    }
    if (names.items.len == 0) return "";
    names.items.sort();
    var out: []const u8 = "";
    for n in names.items[0..#min(3, names.items.len)] {
        out = fmt.alloc_print(b.al(), $"{out}{if (out.len == 0) "" else ", "}'.{n}(…)'");
    }
    return fmt.alloc_print(b.al(), $" (make one with {out})");
}

pub fn mismatch(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const ns = tname_pair(b, to, e.ty);
    var hint = mismatch_hint(b, e, to);
    const in_variant = if (hint.len == 0) variant_for(b, e, to) else "";
    if (in_variant.len != 0) hint = fmt.alloc_print(b.al(), $" (say which one it is: {in_variant})");
    b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"expected {ns[0]}, found {ns[1]}{hint}"));
    if (hint.len == 0) spelling.type_note(b, to);
    member_fix(b, e, to);
    null_check_fix(b, e, to);
    interface_fix(b, e, to);
    address_fix(b, e, to);
    quote_fix(b, e, to);
    if (its_items(b, e, to) != null)
        b.x.c.fix("write '.items'", .{ .unit = e.span.unit, .begin = e.span.end, .end = e.span.end }, ".items");
    first_item_fix(b, e, to);
    if (random_of(b, e, to)) |new| b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new)
    else number_fix(b, e, to);
    if (e.ty.is_numeric() and to.data == .vector and to.data.vector.rows == 0 and text_of(b, e).len != 0) {
        const new = fmt.alloc_print(b.al(), $"#splat({text_of(b, e)})");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
    }
    if (as_function(b, e, to)) |new| b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
    return mk_at(b, b.tt().error_t, e.span, .undef);
}

// 要窄的整数、给了 rng.next()、rng.below(n)（u64）：直接要那种类型的。写成 as u32 过得了检查，跑起来几乎每次都放不下
fn random_of(b: *Body, e: *const hir.Expr, to: *const Type) ?[]const u8 {
    if (e.data != .call or !to.is_int()) return null;
    const f = e.data.call.callee;
    if (b.x.c.w.prog.units.items[f.unit].prefix != "std.core.math.random") return null;
    const text = text_of(b, e);
    const cut = text.last_index_of(fmt.alloc_print(b.al(), $".{f.decl.name}(")) ?? return null;
    const args = text[cut + f.decl.name.len + 2 .. text.len - 1];
    return switch (f.decl.name) {
        "next" => fmt.alloc_print(b.al(), $"{text[0..cut]}.int({tname(b, to)})"),
        "below" => fmt.alloc_print(b.al(), $"{text[0..cut]}.range({tname(b, to)}, 0, {args})"),
        else => null
    };
}

// 要切片、给了 List（有 items 字段、正好是那种切片）：怎么写
fn its_items(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    if (to.data != .slice or e.ty.data != .struct_ or text_of(b, e).len == 0) return null;
    const st = e.ty.data.struct_;
    const f = &st.fields.items[st.field_index("items") ?? return null];
    if (f.ty.data != .slice or f.ty.data.slice.elem != to.data.slice.elem) return null;
    return fmt.alloc_print(b.al(), $" (its items are a slice: '{text_of(b, e)}.items')");
}

// 要文字、给了单引号里的字（split('\\n')）：换成双引号
fn quote_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const src = b.x.c.span_text(e.span);
    if (e.ty.data != .untyped_int or !types.is_string(to) or src.len < 3 or src[0] != '\'' or src[^1] != '\'') return;
    const inner = src[1..^1];
    const new = if (inner == "\"") "\"\\\"\""
        else if (inner == "\\'") "\"'\""
        else fmt.alloc_print(b.al(), $"\"{inner}\"");
    b.x.c.fix("write it with double quotes", e.span, new);
}

// 数和数对不上：写上 as。猜的——会不会装不下、丢不丢小数，写的人才知道；先除后转的那种是确定的
fn number_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (!to.is_int() and !to.is_float()) return;
    const src = b.x.c.span_text(e.span);
    if (e.ty.data == .untyped_int and to.data != .slice or src.len == 0) return;
    if (!e.ty.is_int() and !e.ty.is_float()) return;
    if (e.ty.is_int() and to.is_float()) if (before_division(b, e)) |end| return convert_there(b, e, end, tname(b, to));
    const new = fmt.alloc_print(b.al(), $"{zig.operand(b.al(), src)} as {tname(b, to)}");
    b.x.c.guess(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
}

// 这个值在源码里怎么写的（报错里引用）；太长、分几行的是空的
fn text_of(b: *Body, e: *const hir.Expr) []const u8 {
    const text = b.x.c.span_text(e.span);
    return if (text.len <= 40 and text.index_of("\n") == null) text else "";
}

// 要联合、给了一个数或者一段文字（.gap = 8）：装得下它的变体写出来，最多三个；没有是空的
fn variant_for(b: *Body, e: *const hir.Expr, to: *const Type) []const u8 {
    if (to.data != .union_ or !(e.ty.is_numeric() or e.ty.data == .slice)) return "";
    const text = b.x.c.span_text(e.span);
    if (text.len == 0 or text.len > 40 or text.index_of("\n") != null) return "";
    var out: []const u8 = "";
    var n: usize = 0;
    for v in to.data.union_.variants.items {
        const fits_in = v.payload == e.ty
            or (e.data == .int and v.payload.is_numeric())
            or (e.data == .float and v.payload.is_float());
        if (!fits_in) continue;
        n += 1;
        if (n > 3) return fmt.alloc_print(b.al(), $"{out}, …");
        out = fmt.alloc_print(b.al(), $"{out}{if (n == 1) "" else ", "}'.{{ .{v.name} = {text} }}'");
    }
    return out;
}

// 要的是没有参数的函数、给的是它该返回的值（col.int().default(0)）：|| => 0
fn as_function(b: *Body, e: *const hir.Expr, to: *const Type) ?[]const u8 {
    const f = if (to.data == .closure) to.data.closure
        else if (to.data == .pointer) to.data.pointer.elem
        else return null;
    if (f.data != .function or f.data.function.params.len != 0) return null;
    const ret = f.data.function.ret;
    const same = e.ty == ret or (e.data == .int and ret.is_int()) or (e.data == .float and ret.is_float());
    const text = b.x.c.span_text(e.span);
    return if (same and text.len != 0 and text.len <= 60) fmt.alloc_print(b.al(), $"|| => {text}") else null;
}

// 要指向一项的指针（C 的 T * 参数都是它）、给了指着一串的（xs.ptr）或者切片：转一下写 as
fn first_item(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    const one = if (to.data == .optional) to.data.optional else to;
    if (one.data != .pointer or one.data.pointer.many) return null;
    const p = one.data.pointer;
    const elem = if (e.ty.data is .pointer q) (if (q.many) q.elem else return null)
        else if (e.ty.data is .slice s) s.elem
        else return null;
    if (elem != p.elem) return null;
    return fmt.alloc_print(b.al(), $"{if (e.ty.data == .slice) ".ptr" else ""} as {tname(b, one)}");
}

fn first_item_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const more = first_item(b, e, to) ?? return;
    const text = b.x.c.span_text(e.span);
    if (text.len == 0 or text.len > 60 or text.index_of("\n") != null) return;
    const simple = is_place(e) or text.ends_with(".ptr");
    const new = if (simple) fmt.alloc_print(b.al(), $"{text}{more}") else fmt.alloc_print(b.al(), $"({text}){more}");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
}

// 要切片给了数组、要 *T 给了 T：前面加 &（是个能取地址的地方；要能写的，它也得能写）
fn address_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const writes = if (to.data is .slice s) (if (e.ty.data is .array x) (if (s.elem == x.elem) !s.is_const else return)
        else return)
        else if (to.data is .pointer p) (if (!p.many and p.elem == e.ty) !p.is_const else return)
        else return;
    if (!is_place(e) or b.x.c.span_text(e.span).len == 0) return;
    const p = addr_of(b, e, .{ .begin = e.span.begin, .end = e.span.end });
    if (p.ty.data != .pointer or (writes and p.ty.data.pointer.is_const)) return;
    const at = Span{ .unit = e.span.unit, .begin = e.span.begin, .end = e.span.begin };
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '&{b.x.c.span_text(e.span)}'"), at, "&");
}

// 要接口的值、给了满足它的东西：&c → &c as Shape，c → &c as Shape。只在那个接口的名字这里看得见、写的是一个简单的式子时给
fn interface_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (to.data != .interface_) return;
    const shown = tname(b, to);
    const text = b.x.c.span_text(e.span);
    if (text.len == 0 or text.index_of(" ") != null or lookup(b.x.c, shown, e.span) == null) return;
    const from = if (e.ty.data == .pointer) e.ty.data.pointer.elem else e.ty;
    if (from.named() == null or satisfies(b, from, to.data.interface_) != null) return;
    if (e.ty.data != .pointer and !is_place(e)) return;
    const new = fmt.alloc_print(b.al(), $"{if (e.ty.data == .pointer) "" else "&"}{text} as {shown}");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
}

// "red" 用在要枚举的地方、这个枚举有叫这个的成员：成员的名字（差的是写法，.red）
fn member_as_text(e: *const hir.Expr, to: *const Type) ?[]const u8 {
    const et = if (to.data == .optional) to.data.optional else to;
    if (e.data != .str or et.data != .enum_ or et.data.enum_.member_index(e.data.str) == null) return null;
    return e.data.str;
}

// "a" 用在要一个字符的地方：别的语言里字符和文本一个写法。给出单引号的写法；不是这种情况是 null
fn char_as_text(b: *Body, e: *const hir.Expr, to: *const Type) ?[]const u8 {
    if (e.data != .str or e.data.str.len != 1) return null;
    // 字符的类型：u8（字节）、u21 / u32（码点）
    const bits = if (to.data == .int and !to.data.int.is_signed) to.data.int.bits else 0;
    if (bits != 8 and bits != 21 and bits != 32) return null;
    const src = b.x.c.span_text(e.span);
    if (src.len < 3 or src[0] != '"' or src[src.len - 1] != '"') return null;
    const inner = src[1 .. src.len - 1];
    if (inner == "'") return "'\\''";
    if (inner == "\\\"") return "'\"'";
    return fmt.alloc_print(b.al(), $"'{inner}'");
}

// e 后面紧跟着的 or（别的语言里 x or 默认值、x || 默认值）的位置
fn or_after(b: *Body, e: *const hir.Expr) ?Span {
    const c = b.x.c;
    if (e.span.unit >= c.w.prog.units.items.len or e.span.end <= e.span.begin) return null;
    const text = c.w.prog.units.items[e.span.unit].text;
    var i = e.span.end as usize;
    while (i < text.len and text[i] == ' ') i += 1;
    const rest = text[i..];
    if (!rest.starts_with("or ") and !rest.starts_with("|| ")) return null;
    return .{ .unit = e.span.unit, .begin = i as u32, .end = i as u32 + 2 };
}

// if (v)、while (v)、if (!v)：v 是可空的、整个条件就是它（两边紧挨着括号）——换成和 null 比；v or 默认值：换成 ?? / catch
fn null_check_fix(b: *Body, e: *const hir.Expr, to: *const Type) void {
    if (to.data != .bool_) return;
    if (e.ty.data == .optional or e.ty.data == .error_union) {
        if (or_after(b, e)) |at| {
            // 后面是字面量的（x or 0、x or "none"）一定是要默认值；别的也可能是在问“有没有”，只当猜测
            const word = if (e.ty.data == .optional) "??" else "catch";
            const text = b.x.c.w.prog.units.items[at.unit].text;
            var i = at.end as usize;
            while (i < text.len and text[i] == ' ') i += 1;
            const literal = i < text.len
                and ((text[i] >= '0' and text[i] <= '9') or text[i] == '"' or text[i] == '\'' or text[i] == '-');
            const title = fmt.alloc_print(b.al(), $"write '{word}'");
            if (literal) b.x.c.fix(title, at, word) else b.x.c.guess(title, at, word);
            return;
        }
    }
    if (e.ty.data != .optional) return;
    const c = b.x.c;
    if (e.span.unit >= c.w.prog.units.items.len) return;
    const text = c.w.prog.units.items[e.span.unit].text;
    if (e.span.begin == 0 or e.span.end as usize >= text.len or e.span.end <= e.span.begin) return;
    if (text[e.span.end] != ')') return;
    if (text[e.span.begin - 1] == '(') {
        c.fix("compare it with null", .{ .unit = e.span.unit, .begin = e.span.end, .end = e.span.end }, " != null");
    } else if (e.span.begin >= 2 and text[e.span.begin - 1] == '!' and text[e.span.begin - 2] == '(') { // if (!v)
        const name = text[e.span.begin..e.span.end];
        c.fix(
            "compare it with null",
            .{ .unit = e.span.unit, .begin = e.span.begin - 1, .end = e.span.end },
            fmt.alloc_print(b.al(), $"{name} == null")
        );
    }
}

// if (flags & 8)、if (!n)（C 的写法）：整数当真假——换成和 0 比，前面有 ! 的是 == 0
fn zero_check_fix(b: *Body, e: *const hir.Expr, to: *const Type) void {
    const c = b.x.c;
    if (to.data != .bool_ or !e.ty.is_int() or e.ty.is_untyped() or e.span.unit >= c.w.prog.units.items.len) return;
    const text = c.w.prog.units.items[e.span.unit].text;
    var at = e.span;
    if (at.begin == 0 or at.end as usize >= text.len or at.end <= at.begin) return;
    const value = zig.operand(b.al(), text[at.begin..at.end]);
    if (at.begin >= 2 and text[at.begin - 1] == '(' and text[at.end] == ')' and text[at.begin - 2] == '!') { // !(flags & 8)
        at.begin -= 1;
        at.end += 1;
    }
    const not = text[at.begin - 1] == '!';
    if (not) at.begin -= 1;
    const new = fmt.alloc_print(b.al(), $"{value} {if (not) "==" else "!="} 0");
    c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
}

// 刚报的那条挂上“写成 .red”、“写成 'a'”的改法
fn member_fix(b: *Body, e: *const hir.Expr, to: *const Type) void {
    zero_check_fix(b, e, to);
    if (random_of(b, e, to) != null) return; // 有更准的改法
    if (e.ty.is_int() and to.is_int() and !e.ty.is_untyped() and b.x.c.span_text(e.span).len != 0) {
        const new = fmt.alloc_print(b.al(), $"{zig.operand(b.al(), b.x.c.span_text(e.span))} as {tname(b, to)}");
        b.x.c.guess(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new); // 装不装得下由人看
    }
    if (char_as_text(b, e, to)) |quoted| b.x.c.fix(fmt.alloc_print(b.al(), $"write {quoted}"), e.span, quoted);
    const name = member_as_text(e, to) ?? return;
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '.{name}'"), e.span, fmt.alloc_print(b.al(), $".{name}"));
}

// 要的函数按指针收、给的按值收（PriorityQueue 的比较函数，fn less(a: Item, b: Item)）：参数该怎么写
pub fn by_pointer(b: *Body, from: *const Type, to: *const Type) ?[]const u8 {
    const have = signature_of(from) ?? return null;
    const want = signature_of(to) ?? return null;
    if (have.params.len != want.params.len or have.ret != want.ret) return null;
    var differs = false;
    for x, i in have.params, [0..) {
        const w = want.params[i];
        if (x == w) continue;
        if (w.data != .pointer or w.data.pointer.many or w.data.pointer.elem != x) return null;
        differs = true;
    }
    if (!differs) return null;
    var list: []const u8 = "";
    for w, i in want.params, [0..) { list = fmt.alloc_print(b.al(), $"{list}{if (i == 0) "" else ", "}{tname(b, w)}"); }
    return fmt.alloc_print(
        b.al(), $" (it's called with addresses: its parameters are to be ({list}), and '.*' or '.field' reads them)"
    );
}

pub fn signature_of(t: *const Type) ?types.FnInfo {
    return switch (t.data) {
        .function => |f| f,
        .pointer => |p| if (p.elem.data == .function) p.elem.data.function else null,
        .closure => |c| c.data.function,
        else => null
    };
}

// 类型对不上时常见的几种：差一步就对了的，说出那一步（“expected i32, found ?i32”后面接的半句）
fn mismatch_hint(b: *Body, e: *hir.Expr, to: *Type) []const u8 {
    if (as_function(b, e, to)) |new| return fmt.alloc_print(b.al(), $": it wants a function, '{new}'");
    const from = e.ty;
    if (by_pointer(b, from, to)) |how| return how;
    if (its_items(b, e, to)) |how| return how;
    if (member_as_text(e, to)) |name|
        return fmt.alloc_print(b.al(), $" (a member is written with a dot: '.{name}')");
    if (random_of(b, e, to)) |new|
        return fmt.alloc_print(
            b.al(), $" (a random {tname(b, to)} is '{new}': 'as' panics on the ones that don't fit)"
        );
    if (from.is_int() and to.is_int()) return " (narrowing or changing the sign needs 'as')";
    if (from.is_int() and to.is_float()) if (before_division(b, e)) |end|
        return fmt.alloc_print(
            b.al(), $" (an integer division drops the rest, so convert before it: '{with_as(b, e, end, tname(b, to))}')"
        );
    if (from.is_numeric() and to.is_numeric()) return " (convert with 'as')";
    if (from.is_numeric() and to.data == .vector and to.data.vector.rows == 0 and text_of(b, e).len != 0) // num.clamp(p, 0, hi)
        return fmt.alloc_print(b.al(), $" (the same in every lane is '#splat({text_of(b, e)})')");
    if (from.is_numeric() and to.data == .struct_) return made_from(b, to); // thread.sleep(10)
    if (to.data == .array and from.data == .slice and to.data.array.elem == from.data.slice.elem) // .magic = bytes[0..4]
        return fmt.alloc_print(
            b.al(),
            $" (a slice whose length is known is copied into an array with '.*': 'xs[0..{to.data.array.len}].*')"
        );
    const text = b.x.c.span_text(e.span);
    // vars.get(n) ?? error.unknown：算到一半要放弃，是 return
    if (from.data == .error_set and text.starts_with("error.") and to.data != .error_union)
        return fmt.alloc_print(b.al(), $" (to give up with that error from here, write 'return {text}')");
    // 要接口的值、给了满足它的东西：转成接口值要显式写 as，而且是从指针转（接口值指着那个东西，不存一份）；不满足的说差在哪
    if (to.data == .interface_) {
        const it = to.data.interface_;
        const shown = tname(b, to);
        const short = text.len != 0 and text.len <= 40 and text.index_of("\n") == null;
        if (from.data == .pointer) {
            if (satisfies(b, from.data.pointer.elem, it)) |why| return fmt.alloc_print(b.al(), $": {why}");
            return fmt.alloc_print(
                b.al(), $": an interface value is made with 'as', write '{if (short) text else "p"} as {shown}'"
            );
        }
        if (from.named() != null) {
            if (satisfies(b, from, it)) |why| return fmt.alloc_print(b.al(), $": {why}");
            if (short and is_place(e))
                return fmt.alloc_print(
                    b.al(),
                    $": an interface value points at the thing (it holds no copy) and is made with 'as', write '&{text} as {shown}'"
                );
            return fmt.alloc_print(
                b.al(),
                $": an interface value points at the thing (it holds no copy): keep this in a variable and write '&x as {shown}'"
            );
        }
    }
    // 要指向一项的指针、给了数组的地址（C 的函数的 T* 参数常这样）：指向第一项的写 &a[0]
    const one = if (to.data == .optional) to.data.optional else to;
    if (one.data == .pointer
            and !one.data.pointer.many
            and from.data == .pointer
            and !from.data.pointer.many
            and from.data.pointer.elem.data == .array
            and from.data.pointer.elem.data.array.elem == one.data.pointer.elem) {
        const shown = if (text.starts_with("&") and text.len <= 40 and text.index_of("\n") == null) text else "&a";
        return fmt.alloc_print(
            b.al(), $" (this points at the whole array; a pointer to its first item is written '{shown}[0]')"
        );
    }
    if (first_item(b, e, to)) |more|
        return fmt.alloc_print(
            b.al(),
            $" (that points to one item, as a C 'T *' does here: write '{if (text.len != 0 and text.len <= 40) text else "xs"}{more}')"
        );
    // 引号用错了：'a' 是一个字（整数），"a" 是字符串
    if (from.data == .untyped_int and text.starts_with("'") and to.data == .slice)
        return " (a string is written with double quotes; single quotes are one character, an integer)";
    // 字符的类型：u8（字节）、u21 / u32（码点）；别的整数要的多半是个数，不提引号
    const bits = if (to.data == .int and !to.data.int.is_signed) to.data.int.bits else 0;
    const char_like = bits == 8 or bits == 21 or bits == 32;
    if (e.data == .str and char_like) {
        if (bits == 8 and e.data.str.len > 1) // out.push("abc")
            return " (that's a piece of text, a u8 is one byte: on the end of a List(u8) text goes with 'append_slice(s)')";
        const quoted = char_as_text(b, e, to) ?? "'a'";
        return fmt.alloc_print(
            b.al(), $" (one character is written with single quotes: {quoted}; double quotes are a string)"
        );
    }
    // s.find("b")：这些方法要的是编译好的正则
    if (e.data == .str and to.data == .pointer and tname(b, to.data.pointer.elem).ends_with("Regex"))
        return " (this takes a compiled pattern, 'regex.compile(a, \"…\")' from std.core.text.regex; plain text is looked for with 's.index_of(\"…\")' (its position, or null) or 's.contains(\"…\")')";
    if (from.data == .untyped_int and text.starts_with("'") and to.data == .pointer
            and tname(b, to.data.pointer.elem).ends_with("Regex"))
        return " (this takes a compiled pattern; one character is looked for with 's.index_of_byte(c)': its position, or null)";
    const from_number = from.is_int() or from.data == .untyped_int;
    const to_number = to.is_int() or to.data == .untyped_int;
    if (to.data == .bool_ and from.data == .untyped_int) return " (a bool is 'true' or 'false')";
    if (to.data == .bool_ and from.is_int()) return if (text.contains(".compare("))
        " (a bool is needed here: 'x.compare(y) < 0' is whether x comes first)"
        else " (a bool is needed here: compare it, e.g. 'x != 0')";
    if (to.data == .bool_ and from.data == .slice)
        return " (a slice isn't true or false: whether it has anything in it is 'xs.len != 0')";
    if (to.data == .bool_ and from.data == .pointer)
        return " (a pointer isn't true or false, and a plain one is never null: one that may be missing has the type '?*T' and is compared, 'p != null')";
    if (to.data == .bool_ and from.data == .optional) {
        if (or_after(b, e) != null)
            return ": 'or' joins bools; a value to use when it's null is written 'x ?? other' (whether it has one is 'x != null')";
        return " (an optional isn't a bool: compare it, 'x != null'; 'x ?? other' gives a value to use when it's null)";
    }
    if (to.data == .bool_ and from.data == .error_union) {
        if (or_after(b, e) != null)
            return ": 'or' joins bools; a value to use instead of the error is written 'f() catch other'";
        return " (it may be an error, not a bool: 'f() catch other' gives a value to use instead; 'if (f()) |v| { … } else |e| { … }' takes both ways)";
    }
    if ((from.data == .bool_ and to_number)
            or (from.data == .enum_ and to_number)
            or (from_number and to.data == .enum_))
        return " (bool, enums and integers don't convert on their own: write 'as')";
    switch (from.data) {
        .optional => |inner| {
            if (inner == to)
                return " (it may be null: give a default with '??', or unwrap it with '.!' or 'if (x) |v|')";
        },
        .error_union => |eu| {
            if (eu.payload == to) return " (it may be an error: handle it with 'try', 'catch' or '.!')";
        },
        .pointer => |p| {
            if (!p.many and p.elem == to) return " (it's a pointer: read what it points at with '.*')";
            // &cart，cart 是 const
            if (p.is_const and !p.many and p.elem.data is .array arr and to.data is .slice s and s.elem == arr.elem)
                return " (the array is const, and a '[]T' can write to its items: take a '[]const T' where they're only read, or declare the array with 'var')";
            if (to.data == .pointer and to.data.pointer.elem == p.elem and to.data.pointer.many == p.many
                    and p.is_const and !to.data.pointer.is_const)
                return " (it points at read-only data: a '*const' pointer can't become a writable one)";
        },
        .slice => |s| {
            if (to.data == .pointer and to.data.pointer.many and to.data.pointer.elem == s.elem)
                return " (a slice's pointer is its '.ptr')";
            if (to.data == .slice and to.data.slice.elem == s.elem and s.is_const and !to.data.slice.is_const)
                return " (it's read-only: a '[]const' slice can't become a writable one)";
        },
        .array => |arr| {
            if (to.data == .slice and to.data.slice.elem == arr.elem) return " (take a slice of the array: '&x')";
        },
        else => {},
    }
    if (to.data == .pointer and !to.data.pointer.many and to.data.pointer.elem == from)
        return " (pass its address: '&x')";
    if (from.data == .function or from.data == .closure) { // testing.allocator：函数本身，没调
        const f = if (from.data == .closure) from.data.closure.data.function else from.data.function;
        if (f.params.len == 0 and f.ret == to)
            return fmt.alloc_print(b.al(), $" (this is the function itself: call it, '{text}()')");
    }
    return untyped_literal(b, e, to) ?? "";
}

// const paint = .{ .main = … }; 再把 paint 交给要 Colors 的地方：没写类型的 .{ … } 存下来时已经定成它自己的一种类型，
// 该在写它的地方写上类型。x 本身、x 的地址都算
fn untyped_literal(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    const pointed = e.ty.data == .pointer and !e.ty.data.pointer.many;
    const from = if (pointed) e.ty.data.pointer.elem else e.ty;
    if (from.data != .struct_ or from.data.struct_.shape == .declared) return null;
    var want = if (to.data == .optional) to.data.optional else to;
    if (pointed) want = switch (want.data) {
        .pointer => |p| p.elem,
        .slice => |s| s.elem,
        else => return null
    };
    const many = pointed and to.data == .slice;
    if (!many and (want.data != .struct_ or want.data.struct_.shape != .declared)) return null;
    var text = b.x.c.span_text(e.span);
    if (text.starts_with("&")) text = text[1..];
    const short = text.len != 0 and text.len <= 40 and text.index_of("\n") == null and !text.starts_with(".{");
    const typed = if (many) fmt.alloc_print(b.al(), $"[_]{tname(b, want)}") else tname(b, want);
    return fmt.alloc_print(
        b.al(),
        $" (a '.{{ … }}' kept in a variable has a type of its own; give it this one where it's written: '{if (short) text else "x"} = {typed}{{ … }}')"
    );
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
    b.x.c.err(
        "S002", at,
        fmt.alloc_print(
            b.al(),
            $"converting between f80 and f128 calls compiler-rt's __extendxftf2 / __trunctfxf2, which {t.name()} doesn't have (its long double is binary128, not x87's); convert through f64"
        )
    );
    return false;
}

// to 是不是 from 包了几层 ? / ! 的样子（?D、!D、!?D）
fn wraps(to: *Type, from: *Type) bool {
    var t = to;
    while (true) {
        t = switch (t.data) {
            .optional => |x| x,
            .error_union => |eu| eu.payload,
            else => return false,
        };
        if (t == from) return true;
    }
}

pub fn coerce(b: *Body, e: *hir.Expr, to0: ?*Type) *hir.Expr {
    const to = to0 ?? return e;
    const from = e.ty;
    if (from == to or is_err(to) or is_err(from) or to.data == .anyval or from.data == .noreturn) return e;
    // .magic = "BM"：文字正好那么长的，直接是一段定长的字节（2026-12-27 自己定的，同 C；多了少了都报）
    // 要 *const [4]u8 的（chunk(&out, "IHDR", …)）就指着那段文字：它是常量，一直在
    const by_address = to.data == .pointer and !to.data.pointer.many and to.data.pointer.is_const;
    const lands = if (by_address) to.data.pointer.elem else to;
    if (e.data is .str text) if (lands.data is .array want) {
        if (want.elem == b.tt().u8_t() and want.len == text.len)
            return if (by_address) cast_to(b, e, to, .slice_ptr)
                else array_from(b, e, want.len, .{ .begin = e.span.begin, .end = e.span.end });
        if (want.elem == b.tt().u8_t()) {
            b.x.c.err(
                "S002", e.span,
                fmt.alloc_print(b.al(), $"this text is {text.len} bytes, {tname(b, lands)} holds {want.len}")
            );
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
    };
    if (to.data == .union_ and to.data.union_.choice) {
        if (from.data == .union_ and from.data.union_.choice) return widen_choice(b, e, to);
        var match: ?u32 = null;
        for v, i in to.data.union_.variants.items, [0..) {
            if (v.name == "null" or v.payload.data == .void_) continue;
            if (v.payload != from
                    and !(from.data == .untyped_int and v.payload.is_int())
                    and !(from.data == .untyped_float and v.payload.is_float()))
                continue;
            if (match != null) {
                b.x.c.err(
                    "S002", e.span,
                    fmt.alloc_print(
                        b.al(),
                        $"multiple alternatives of {tname(b, to)} accept this literal; use 'as' to select its type"
                    )
                );
                return mk_at(b, b.tt().error_t, e.span, .undef);
            }
            match = i as u32;
        }
        const which = match ?? return mismatch(b, e, to);
        const payload = coerce(b, e, to.data.union_.variants.items[which].payload);
        if (is_err(payload.ty)) return payload;
        return mk_at(b, to, e.span, .{ .union_init = .{ .variant = which, .payload } });
    }
    // distinct 的值包成它自己的 ?D / !D / !?D：照常（下面的 switch 包），不算混用
    const wraps_self = wraps(to, from);
    if ((from.distinct_name != null or to.distinct_name != null) and !from.is_untyped() and !wraps_self) {
        const ns = tname_pair(b, to, from);
        b.x.c.err(
            "S002", e.span,
            fmt.alloc_print(
                b.al(), $"expected {ns[0]}, found {ns[1]}: a distinct type doesn't mix with others (convert with 'as')"
            )
        );
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (to.is_decimal()) { // 十进制：字面量精确落地、窄的十进制、装得下的整数（sema/decimals.bsl）
        if (to_decimal(b, e, to)) |r| return r;
    }
    if (to.is_fixed()) { // 定点：只有字面量（舍入到最近的一格，sema/fixed_point.bsl）
        if (to_fixed(b, e, to)) |r| return r;
    }
    if (from.data == .enum_literal and e.data == .if_expr and to.data != .enum_literal) { // if (c) .a else .b：两支各自落下去
        const f = e.data.if_expr;
        const then = coerce(b, f.then, to);
        const otherwise = coerce(b, f.otherwise, to);
        if (is_err(then.ty) or is_err(otherwise.ty)) return mk_at(b, b.tt().error_t, e.span, .undef);
        return mk_at(b, to, e.span, .{ .if_expr = .{ .cond = f.cond, .then, .otherwise } });
    }
    // 枚举字面量碰到有类型的地方：照那个类型重新查 .名字。要的就是包着枚举字面量的（?T、!T，T 是 comptime x: $T 收的 .left）：
    // 没有可查的成员，照常包（下面的 switch）——再去查会回到这里，没完没了
    if (from.data == .enum_literal and e.data == .str and !wraps_self) {
        if (to.data == .enum_literal) return e;
        var node = ast.Node{
            .span = .{ .begin = e.span.begin, .end = e.span.end },
            .data = .{ .enum_lit = e.data.str }
        };
        return enum_lit(b, &node, e.data.str, to);
    }
    switch (to.data) {
        .error_union => |tu| {
            if (from.data == .error_union) { // ![]u8 → ![]const u8：表示一样
                if (types.can_requalify(from.data.error_union.payload, tu.payload))
                    return cast_to(b, e, to, .error_set);
                return mismatch(b, e, to);
            }
            if (from.data == .error_set) return mk_at(b, to, e.span, .{ .err_wrap_err = e }); // return error.x
            const inner = coerce(b, e, tu.payload); // T → !T
            if (is_err(inner.ty)) return inner;
            if (tu.payload.data == .void_) { // !void 没有值：右边是调用这类有副作用的要先算（return list.push(a, x); 以前被丢掉）
                const ok = mk_at(b, to, e.span, .{ .err_wrap_ok = null });
                if (inner.data == .undef) return ok;
                const pre = new_block(b, .{ .begin = e.span.begin, .end = e.span.end });
                pre.stmts.push(b.al(), st(b, .{ .begin = e.span.begin, .end = e.span.end }, .{ .expr = inner }));
                return mk_at(b, to, e.span, .{ .stmt_expr = .{ .body = pre, .value = ok } });
            }
            return mk_at(b, to, e.span, .{ .err_wrap_ok = inner });
        },
        .optional => |elem| {
            if (from == elem) return mk_at(b, to, e.span, .{ .opt_wrap = e }); // ?T → ??T（容器里放可选的值：RawList(?T).pop）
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
    if (e.data == .str
            and to.data == .pointer
            and to.data.pointer.many
            and to.data.pointer.is_const
            and to.data.pointer.elem == b.tt().u8_t())
        return cast_to(b, e, to, .slice_ptr);
    if (e.data == .str
            and to.data == .slice
            and to.data.slice.zero_end
            and to.data.slice.is_const
            and to.data.slice.elem == b.tt().u8_t())
        return cast_to(b, e, to, .slice_to_const);
    if (from.data == .untyped_int) {
        if (e.data != .int) { // 没定类型的整数总是检查时折好的常量；折不出来的是前面报过错的
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        const v = e.data.int;
        if (to.is_int()) {
            if (!fits(v, to)) {
                b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant {v} doesn't fit in {tname(b, to)}"));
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
    if (from.is_float()
            and to.is_float()
            and from.data.float != to.data.float
            and from.data.float.widens_to(to.data.float)) {
        if (!float_resize_ok(b, from, to, e.span)) return mk_at(b, b.tt().error_t, e.span, .undef);
        return cast_to(b, e, to, .float_resize);
    }
    switch (from.data) {
        .pointer => |fp| {
            switch (to.data) {
                .pointer => |tp| {
                    if (tp.many
                            and !fp.many
                            and fp.elem.data == .array
                            and fp.elem.data.array.elem == tp.elem
                            and (tp.is_const or !fp.is_const)
                            and (tp.is_volatile or !fp.is_volatile))
                        return cast_to(b, e, to, .ptr_cast);
                    if (types.can_requalify(from, to)) return cast_to(b, e, to, .slice_to_const);
                    if (!tp.many
                            and !fp.many
                            and tp.elem == b.tt().anyopaque()
                            and (tp.is_const or !fp.is_const)
                            and (tp.is_volatile or !fp.is_volatile)
                            and fp.elem.data != .function)
                        return cast_to(b, e, to, .ptr_cast);
                },
                .slice => |ts| {
                    if (!fp.many
                            and !fp.is_volatile
                            and fp.elem.data == .array
                            and fp.elem.data.array.elem == ts.elem
                            and (ts.is_const or !fp.is_const))
                        return cast_to(b, e, to, .array_ptr_to_slice);
                },
                else => {},
            }
        },
        .slice => if (types.can_requalify(from, to)) return cast_to(b, e, to, .slice_to_const),
        else => {},
    }
    return mismatch(b, e, to);
}

// 里面有整数除法的整数算式（x / w * 2）：该转成小数的是除法左边最前头的那个，给出它在哪儿结束；没有除法是 null
fn before_division(b: *Body, e: *const hir.Expr) ?u32 {
    var at = e;
    var found: ?*const hir.Expr = null;
    while (at.data is .binary q) {
        if (q.op == .div and at.ty.is_int()) found = at;
        at = q.lhs;
    }
    var l: *const hir.Expr = (found ?? return null).data.binary.lhs;
    while (l.data is .binary q) {
        if (q.op != .mul and q.op != .div) break;
        l = q.lhs;
    }
    if (l.data == .int and l.ty.is_untyped()) return null;
    // 括号不在 HIR 的位置里：(a + b) / 2 转在括号后面
    const text = b.x.c.w.prog.units.items[l.span.unit].text;
    var end = l.span.end;
    var begin = l.span.begin;
    while (begin > 0 and text[begin as usize - 1] == '(' and end as usize < text.len and text[end as usize] == ')'
            and begin > e.span.begin) {
        begin -= 1;
        end += 1;
    }
    return if (end <= e.span.end) end else null;
}

// e 的源码，在 end 那儿插上 as to
fn with_as(b: *Body, e: *const hir.Expr, end: u32, to: []const u8) []const u8 {
    const text = b.x.c.span_text(e.span);
    const at = (end - e.span.begin) as usize;
    return fmt.alloc_print(b.al(), $"{text[0..at]} as {to}{text[at..]}");
}

fn convert_there(b: *Body, e: *const hir.Expr, end: u32, to: []const u8) void {
    b.x.c.fix(
        "convert before dividing", .{ .unit = e.span.unit, .begin = end, .end = end },
        fmt.alloc_print(b.al(), $" as {to}")
    );
}

// total / n、1.5 * n：一边浮点（字面量也算）、一边是整数的变量——说把整数那边转成浮点，带改法；不是这样的给 false
fn int_beside_float(b: *Body, x: *hir.Expr, y: *hir.Expr, op_span: ast.Span) bool {
    const n = if (x.ty.is_int()) x else y;
    const f = if (n == x) y.ty else x.ty;
    if (!n.ty.is_int() or (!f.is_float() and f.data != .untyped_float)) return false;
    const old = b.x.c.span_text(n.span);
    const to = if (f.is_float()) tname(b, f) else "f64";
    if (before_division(b, n)) |end| { // x / w * 3.5：(x / w) as f64 已经丢了余数
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, x.ty)} and {tname(b, y.ty)} (an integer division drops the rest, so convert before it: '{with_as(b, n, end, to)}')"
        );
        convert_there(b, n, end, to);
        return true;
    }
    const new = if (old.index_of(" ") == null) fmt.alloc_print(b.al(), $"{old} as {to}")
        else fmt.alloc_print(b.al(), $"({old}) as {to}");
    rep(
        b, "S002", op_span,
        $"the two sides have different types: {tname(b, x.ty)} and {tname(b, y.ty)} (convert the integer: '{new}')"
    );
    if (old.len != 0) b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    return true;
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
        rep(
            b, "S002", op_span,
            $"this mixes {tname(b, ta)} and {tname(b, tb)} (a distinct type doesn't mix with others; convert one with 'as')"
        );
        return false;
    }
    if (ta.is_untyped() and tb.is_untyped()) { // 一个整数一个小数：整数变成（精确的）小数
        if (ta.data == .untyped_int) {
            x.* = rat_expr(b, x.*.span, rat_of(b, x.*));
        } else {
            y.* = rat_expr(b, y.*.span, rat_of(b, y.*));
        }
        return true;
    }
    if ((ta.data == .untyped_float or tb.data == .untyped_float) and int_beside_float(b, x.*, y.*, op_span))
        return false; // 1.5 * n
    if (ta.is_untyped() or (ta.data == .enum_literal and tb.data != .enum_literal)) { // if (c) .r else prev：.r 照另一边的类型查
        x.* = coerce(b, x.*, tb);
        return !is_err(x.*.ty);
    }
    if (tb.is_untyped() or (tb.data == .enum_literal and ta.data != .enum_literal)) {
        y.* = coerce(b, y.*, ta);
        return !is_err(y.*.ty);
    }
    if (ta.data == .slice and tb.data == .slice and ta.data.slice.elem == tb.data.slice.elem) {
        // 两边都变成装得下它们的那一种：有一边只读就只读，有一边不带结尾的 0 就不带（z == s 和 s == z 一样能写）
        const sa = ta.data.slice;
        const sb = tb.data.slice;
        const both = b.tt().slice_z(sa.elem, sa.is_const or sb.is_const, sa.zero_end and sb.zero_end);
        if (ta != both) x.* = coerce(b, x.*, both);
        if (tb != both) y.* = coerce(b, y.*, both);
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
            rep(
                b, "S008", op_span,
                $"signed and unsigned integers don't mix ({tname(b, ta)} and {tname(b, tb)}); convert one side with 'as'"
            );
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
            rep(
                b, "S008", op_span,
                $"{tname(b, ta)} and {tname(b, tb)} don't mix (neither holds every value of the other); convert one side with 'as'"
            );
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
    // c == "red"：枚举和写成文本的成员名
    const text = if (member_as_text(y.*, ta) != null) y.* else x.*;
    const enum_t = if (text == y.*) ta else tb;
    if (member_as_text(text, enum_t)) |name| {
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)} (a member is written with a dot: '.{name}')"
        );
        member_fix(b, text, enum_t);
        return false;
    }
    // s[0] == "a"：一个字节和写成文本的一个字符
    const one = if (char_as_text(b, y.*, ta) != null) y.* else x.*;
    if (char_as_text(b, one, if (one == y.*) ta else tb)) |quoted| {
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)} (one character is written with single quotes: {quoted}; double quotes are a string)"
        );
        member_fix(b, one, if (one == y.*) ta else tb);
        return false;
    }
    if (int_beside_float(b, x.*, y.*, op_span)) return false;
    if ((ta.data == .error_union and tb.data == .error_set) or (tb.data == .error_union and ta.data == .error_set)) {
        const whole = if (ta.data == .error_union) ta else tb;
        rep(
            b, "S002", op_span,
            $"a {tname(b, whole)} holds a value or an error, take it apart first: 'if (x) |v| {{ … }} else |e| {{ … e == error.name … }}' (in a test: 'try #expect_error(error.name, f())')"
        );
        return false;
    }
    rep(b, "S002", op_span, $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)}");
    return false;
}
