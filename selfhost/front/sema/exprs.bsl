//*
表达式：字面量、名字、运算和常量的折叠、as、字段和下标、切片。
值落到要的类型上（coerce）、两边统一（unify）在 coerce.bsl，结构体 / 联合 / 数组的字面量在 literals.bsl，可选和错误在 optionals.bsl，
位字段和位标志在 bitfields.bsl。
*//

import .dangling;
import .code_index.{
    force_type_members, index_guessed_member, is_placeholder_type, set_tentative, index_binding, index_expr,
    index_member, index_builtin, index_callee, index_untyped_global, index_untyped_local, probing, probe_names,
    probe_type
};
import std.core.mem;
import std.core.fmt;
import std.core.math;
import std.core.text.ascii;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .regions;
import .spelling;
import .phrasebook;
import .foreign_library.{library_value, path_at};
import .whereabouts;
pub import .types.{fits};

// ---------------------------------------------------------------- 表达式

// 查一个表达式并落到 expected 上；整个交出去的局部变量记一下（S106 不管它了）
pub fn expr(b: *Body, n: *ast.Node, expected: ?*Type) *hir.Expr {
    return handed(b, check(b, n, expected), expected);
}

/// 查过的 e 整个交给要 expected 的地方
pub fn handed(b: *Body, e: *hir.Expr, expected: ?*Type) *hir.Expr {
    if (b.let_out(e)) |l| l.copied = true;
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
            if (pending_opt_link(b, n)) |link| return opt_chain(b, n, link);
        },
        else => {},
    }
    switch (n.data) {
        .int_lit => |text| return int_lit(b, n, text),
        .float_lit => |text| return float_lit(b, n, text, expected),
        .comptime_expr => |value| { // comptime e：检查时就算，结果是常量
            // comptime f(x) ?? continue：离开的那边不是编译期跑的，同 (comptime f(x)) ?? continue
            if (value.data is .binary bin) if (bin.op == .question2 and leaves(bin.rhs)) {
                const inner = mem.create(b.al(), ast.Node);
                inner.* = .{
                    .span = .{ .begin = n.span.begin, .end = bin.lhs.span.end },
                    .data = .{ .comptime_expr = bin.lhs }
                };
                var outer = bin;
                outer.lhs = inner;
                return coalesce_expr(b, n, outer);
            };
            // comptime f(x) catch |e| …：先算出 f(x)，是错误还是值这时就定了，另一边不查（e 是那个错误，能放进 #compile_error 的话里）
            if (value.data is .catch_expr c) {
                const inner = mem.create(b.al(), ast.Node);
                inner.* = .{
                    .span = .{ .begin = n.span.begin, .end = c.lhs.span.end },
                    .data = .{ .comptime_expr = c.lhs }
                };
                var outer = c;
                outer.lhs = inner;
                return catch_expr(b, n, outer, expected);
            }
            const outer = b.computing;
            b.computing = true;
            const e = check(b, value, expected);
            b.computing = outer;
            if (is_err(e.ty) or e.ty.is_untyped() or is_constant(e)) return e;
            return ct_eval(b, e, b.at(n.span), false) ?? error_expr(b, n.span);
        },
        .slice => |se| return slice_expr(b, n, se),
        .deref => |base| {
            const keep = b.keep_optional; // 要的是 p.* 这个可空值本身（同取字段的）：只管最外面这一段
            b.keep_optional = false;
            const ptr = check(b, base, null);
            b.keep_optional = keep;
            if (is_err(ptr.ty)) return error_expr(b, n.span);
            if (expected == null or expected.data != .vector)
                if (fixed_slice(b, ptr)) |len| return array_from(b, ptr, len, n.span);
            if (ptr.ty.data != .pointer or ptr.ty.data.pointer.many) {
                const load = if (expected != null and expected.data == .vector and ptr.ty.data == .slice)
                    fmt.alloc_print(
                        b.al(), $" (a vector is read from a slice with '#load({tname(b, expected)}, xs[i..])')"
                    )
                    else if (ptr.ty.data == .optional and ptr.ty.data.optional.data == .pointer) fmt.alloc_print(
                        b.al(),
                        $", which may be null: write '{text_of(b, ptr)}.!.*' when you know it isn't, or 'if ({text_of(b, ptr)}) |p| …'"
                    )
                    else if (ptr.ty.data == .slice)
                    ", whose length isn't in the type: 's[0..4].*' and 's[p .. p + 4].*' copy a piece of a known length into an array"
                    else "";
                rep(b, "S002", n.span, $"'.*' needs a single-item pointer, found {tname(b, ptr.ty)}{load}");
                if (load.contains("#load(")) { // xs[i..][0..8].* → #load(#Vector(8, f32), xs[i..])
                    var from = text_of(b, ptr);
                    if (from.last_index_of("[0..")) |k|
                        if (from[k..].index_of("]") == from.len - k - 1) from = from[0..k];
                    const new = fmt.alloc_print(b.al(), $"#load({tname(b, expected.!)}, {from})");
                    if (from.len != 0) b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
                }
                return error_expr(b, n.span);
            }
            const got = mk(b, ptr.ty.data.pointer.elem, n.span, .{ .deref = ptr });
            return if (keep) got else b.narrowed_path(got, n.span) ?? got; // 判过 p.* != null：是里面的值
        },
        .char_lit => |ch| return mk(b, tt.untyped_int_t, n.span, .{ .int = ch as i512 }),
        .string_lit => |s| {
            braces_without_dollar(b, n, s);
            return mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = s });
        },
        .istring => |parts| {
            if (expected) |x| if (is_err(x)) { // 参数的类型没认出来（fmt 没 import，报过了）：不跟着说它不是常量
                skip_expr(b, n);
                return error_expr(b, n.span);
            };
            if (expected) |x| if (x.data == .int and x.data.int.bits == 8 and !x.data.int.is_signed) { // out.push($"…")
                rep(
                    b, "S002", n.span,
                    $"expected {tname(b, x)}, found a piece of text (on the end of a List(u8) it goes with 'print($\"…\")', one byte with 'push(c)')"
                );
                return error_expr(b, n.span);
            };
            if (at_compile_time(b)) return ct_text(b, n, parts); // 编译期跑的代码里：洞要跑到才知道
            // 洞都是编译期就知道的：就是一个字符串常量（有运行时的洞的不当值：不偷偷分配，syntax.md 第 15 节）
            const how = if (text_maker(b)) |it| fmt.alloc_print(b.al(), $"'{it}.text($\"…\")'")
                else "'fmt.alloc_print(a, $\"…\")' or 'fmt.buf_print(&buf, $\"…\")'";
            const v = ct_istring(b, parts, fmt.alloc_print(
                b.al(), $"an interpolated string used as a value (to build one at run time, write {how})"
            )) ?? {
                offer_alloc_print(b, n);
                return error_expr(b, n.span);
            };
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
                $"'{x.name.name}' can only be named where the test has to hold: an 'if' or 'while' condition, or a part of an 'and' with more after it (for the code after a test that failed: 'const {x.name.name} = if (… is … x) x else return …;')"
            );
            _ = check(b, x.is, null);
            return error_expr(b, n.span);
        },
        .unary => |u| return unary(b, n, u, expected),
        .as_expr => |a| return as_expr(b, n, a),
        .call => |c| {
            if (expected != null or b.call_want.call != n) b.call_want = .{ .call = n, .ty = expected };
            const e = call(b, n, c, expected);
            b.call_want = .{};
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
            //（const T = #elem(P); P == *const T：T 是局部的类型，照类型写）
            const at = if (pt.elem.data == .ident and !pt.many) b.find_local(pt.elem.data.ident) else null;
            if (at != null and at.ty.data != .meta) {
                const name = pt.elem.data.ident;
                rep(
                    b, "S002", n.span,
                    $"'*{name}' is a pointer type here: what '{name}' points at is '{name}.*' (its fields are reached directly, '{name}.x')"
                );
                // (*p).x：括号里的后面还接着字段，直接 p.x
                const whole = b.at(n.span);
                const reached = n_text(b, n.span).starts_with("(")
                    and b.x.c.w.prog.units.items[whole.unit].text[whole.end..].starts_with(".");
                const new = if (reached) name else fmt.alloc_print(b.al(), $"{name}.*");
                b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), whole, new);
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

// 一位数字的值（别的字符在词法里就排除了）
fn digit_value(ch: u8) u64 {
    return ascii.hex_value(ch) ?? 0;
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
    if (name.len == 0) return error_expr(b, n.span); // .{ . 后面还没写名字：语法分析报过了
    if (probing(b.x.c, name)) probe_names(b.ctx(), b, false, expected); // LSP 的补全
    if (b.find_local(name)) |l| {
        l.used = true;
        if (l.stale != null and !b.quiet_stale) report_stale(b, l, n.span);
        if (l.dead_store != null and !b.quiet_stale) dangling.read_after(b, l, n.span);
        if (l.over != null and !b.quiet_stale) read_over(b, l, n.span);
        if (!b.quiet_stale) l.last_read = n.span.begin;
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
                deprecated_use(b.x.c, decl_deprecated(s.decl), name, b.at(n.span), s.span.unit);
                return global_ref(b, g, n.span, n.span);
            },
            .ctor => spelling.needs_params(b.x.c, b.at(n.span), name, s),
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
    if (said_left_out(b.x.c, b.at(n.span), name)) return error_expr(b, n.span);
    if (whereabouts.std_path(b.x.c, b.at(n.span))) |path| {
        rep(b, "S001", n.span, $"unknown name '{name}': {path.how}");
        path.offer(b.x.c);
        return error_expr(b, n.span);
    }
    const path = path_at(b.x.c, b.at(n.span)); // sys.argv、process.argv：模块这里也有的先看整条路径
    if (path.len > name.len) if (library_value(path)) |how| {
        rep(b, "S001", n.span, $"unknown name '{name}': {how}");
        return error_expr(b, n.span);
    };
    if (whereabouts.missing_import(b.x.c, b.at(n.span), name, "name")) return error_expr(b, n.span);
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
    if (gone_by_now(b, name)) |l| { // for x in xs { const last = x; } return last;
        rep(b, "S001", n.span, $"unknown name '{name}': the one above is seen only inside its own condition or block");
        b.x.c.note(l.span, fmt.alloc_print(
            b.al(),
            $"'{name}' is declared here; for the code after that block, declare it before the block and set it inside"
        ));
        return error_expr(b, n.span);
    }
    if (library_value(name) ?? phrasebook.name_elsewhere(name)) |how| {
        rep(b, "S001", n.span, $"unknown name '{name}': {how}");
        return error_expr(b, n.span);
    }
    if (ascii.is_upper(name[0])) if (phrasebook.type_from_std(name)) |x| { // StringBuilder.init(a)、Vec.new()
        rep(b, "S001", n.span, $"unknown name '{name}': {x.how}");
        return error_expr(b, n.span);
    };
    if (whereabouts.another_file(b.x.c, b.at(n.span), name, "name")) return error_expr(b, n.span);
    spelling.rep_like(b, "S001", n.span, $"unknown name '{name}'", name, spelling.of_name(b.x, b, name, false));
    return error_expr(b, n.span);
}

// 这个函数里前面声明过、已经出了作用域的那个局部变量；没有是 null
fn gone_by_now(b: *Body, name: []const u8) ?*const hir.Local {
    var i = b.locals.items.len;
    while (i > 0) {
        i -= 1;
        const l = b.locals.items[i];
        if (!l.hidden and l.name == name) return l;
    }
    return null;
}

// C 的整数常量（宏、枚举成员）放在要别的整数类型的地方：照 C，放得下就是那个类型——win.Sleep(win.INFINITE)、
// .dwFlags = win.A | win.B 里的宏在 C 里是 int，参数、字段是 DWORD。没人要类型时照旧是它自己的（2026-12-31 自己定的，
// 只管 C 头文件里来的；我们自己的常量写了类型就是那个类型）。不是、放不下的是 null
fn c_number(b: *Body, e: *hir.Expr, want0: *Type) ?*hir.Expr {
    const want = if (want0.data == .optional) want0.data.optional else want0;
    if (e.data != .global or e.data.global.is_mut or e.data.global.is_extern) return null;
    if (!e.ty.is_int() or !want.is_int() or e.ty == want or want.is_untyped()) return null;
    const v = hir.const_int(ct_value(b, e)) ?? return null;
    return if (types.fits(v, want)) mk_at(b, want, e.span, .{ .int = v }) else null;
}

// 模块里的名字当值（geo.counter、#field(geo, "counter")）：别的模块 pub 的全局变量；geo.dot 函数当值；geo.Vec2 类型当值
pub fn module_member_value(
    b: *Body, m: *Symbol, base: *ast.Node, name: []const u8, span: ast.Span, name_span: ast.Span, expected: ?*Type
) *hir.Expr {
    const s = module_member(b.x, m, base, name, name_span, false) ?? return error_expr(b, span);
    switch (s.kind) {
        .global => {
            const g = s.global ?? return error_expr(b, span);
            deprecated_use(b.x.c, decl_deprecated(s.decl), name, b.at(span), s.span.unit);
            const e = global_ref(b, g, span, name_span);
            if (b.x.c.w.prog.units.items[g.unit].is_c) if (expected) |want| if (c_number(b, e, want)) |v| {
                index_untyped_global(b, name_span, g); // HIR 里没有 .global 了，用处单独记
                return v;
            };
            return e;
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

// history: List(Entry) = .empty, 这种：同一行前面类型里的 List 在哪
fn plain_list(b: *Body, at: Span) ?Span {
    const text = b.x.c.w.prog.units.items[at.unit].text[0..at.begin];
    const line = if (text.last_index_of("\n")) |i| i + 1 else 0;
    const k = text[line..].index_of(": List(") ?? return null;
    const begin = (line + k + 2) as u32;
    return .{ .unit = at.unit, .begin, .end = begin + 4 };
}

// 类型上取成员当值（T.名字、#field(T, 名字)）：Color.green、Shape.none；Pool(u8).made：类型里的常量、变量；S.Out：类型里的类型；
// Vec2.add：类型上的函数（self 是第一个参数）
pub fn type_member_value(
    b: *Body, t: *Type, name: []const u8, span: ast.Span, name_span: ast.Span, expected: ?*Type
) *hir.Expr {
    if (is_err(t)) return error_expr(b, span);
    if (type_member(b.x.c.w, t, name)) |m| {
        deprecated_use(b.x.c, decl_deprecated(m.decl), name, b.at(name_span), m.span.unit); // M.K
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
    if (name == "len" and (t.data == .array or t.data == .vector and t.data.vector.rows == 0)) { // [8]u8 的、向量类型的：有几个，同值上的 xs.len
        const n = if (t.data is .array x) x.len as i512 else t.data.vector.len as i512;
        return mk(b, b.tt().usize_t(), span, .{ .int = n });
    }
    // i32.max、u64.MAX、f64.infinity：别的语言里类型上的最大 / 最小值
    if (t.is_int() or t.is_float()) {
        if (phrasebook.limit_elsewhere(name, .type)) |how| {
            rep(b, "S012", name_span, $"{tname(b, t)} has no member \'{name}': {how}");
            if (phrasebook.type_limit(b.al(), name, tname(b, t))) |own|
                fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), span, own);
            return error_expr(b, span);
        }
        if (name in .{ "BITS", "bits", "Size", "SIZE" }) { // u32.BITS（Rust）、Integer.SIZE
            const own = fmt.alloc_print(b.al(), $"#bits({tname(b, t)})");
            rep(b, "S012", name_span, $"{tname(b, t)} has no member \'{name}': it's written '{own}'");
            fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), span, own);
            return error_expr(b, span);
        }
    }
    if (t.data == .vector and name in .{ "zero", "ZERO", "Zero", "one", "ONE", "One" }) { // Vec3.zero
        const whole = n_text(b, span);
        const own_type = whole[0 .. whole.last_index_of(".") ?? whole.len];
        const own = if (name[0] in .{ 'z', 'Z' }) fmt.alloc_print(b.al(), $"#zero({own_type})")
            else fmt.alloc_print(b.al(), $"#splat({own_type}, 1)");
        rep(b, "S012", name_span, $"{tname(b, t)} has no member \'{name}': it's written '{own}'");
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), span, own);
        return error_expr(b, span);
    }
    if (t.data is .struct_ st and st.field_index(name) != null) { // Move.what：把类型当成了一个值
        rep(
            b, "S012", name_span,
            $"'{name}' is a field: each {types.brief(b.al(), tname(b, t))} has its own, so it's taken from a value, 'x.{name}' (its type is '#TypeOf(x.{name})')"
        );
        return error_expr(b, span);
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
// LSP：说不出是哪个枚举的 .名字，暂定登记成枚举成员（着色、悬停写着名字）；后来落到了类型上的、真查过的登记优先
fn bare_name(b: *Body, n: *ast.Node, name: []const u8, why: []const u8, called: bool = false) void {
    if (b.x.c.w.opts.index == null) return;
    const at = name_span_at_end(b, n.span, name) ?? return;
    const was = set_tentative(b.x.c, true);
    index_builtin(
        b.x.c,
        b.at(at),
        fmt.alloc_print(b.al(), $".{name} ({why})"),
        if (called) .function else .enum_member,
        .{}
    );
    _ = set_tentative(b.x.c, was);
}

// LSP：query.many(Post, .{ .to = .user_id }) 的 .user_id：编译器只知道是个名字，同一次调用里给了 Post、它正好有这个字段，就登记成它
// （跳转、悬停、改名都跟着）
fn field_word(b: *Body, n: *ast.Node, name: []const u8) bool {
    if (b.x.c.w.opts.index == null) return false;
    for x in [_]?*Type{ b.words_of, b.words_by } {
        const about = x ?? continue;
        if (about.data != .struct_ or about.data.struct_.field_index(name) == null) continue;
        const at = name_span_at_end(b, n.span, name) ?? return false;
        index_member(b.x.c, b.at(at), about, name, false, .{});
        return true;
    }
    return false;
}

/// 同上，写成字符串的：field(Row, "name")、FieldType(T, "x")——编译期的字符串参数，前面给了类型，它正好有这个字段
pub fn index_field_text(b: *Body, n: *ast.Node) void {
    const about = b.words_of ?? return;
    if (about.data != .struct_ or about.data.struct_.field_index(n.data.string_lit) == null) return;
    index_member(b.x.c, b.at(in_quotes(b, n) ?? return), about, n.data.string_lit, false, .{});
}

/// LSP：写成字符串的名字引号里面那一段；没在建索引、不是 "name" 这样的（算出来的、有转义、多行的）是 null
pub fn in_quotes(b: *Body, n: *const ast.Node) ?ast.Span {
    if (b.x.c.w.opts.index == null or n.data != .string_lit) return null;
    const name = n.data.string_lit;
    if (name.len == 0 or n.span.end - n.span.begin != name.len as u32 + 2) return null;
    return .{ .begin = n.span.begin + 1, .end = n.span.end - 1 };
}

pub fn enum_lit(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    const t = expected;
    if (probing(b.x.c, name)) { // .探针：期望的类型的成员、变体、常量；只是个名字的，多半是同一次调用里那个类型的字段
        if (t == null or t.data == .enum_literal) for about in [_]?*Type{ b.words_of, b.words_by } {
            if (about) |x| probe_fields(b.x.c, x);
        };
        probe_type(b.x.c, expected, true);
    }
    // 没有期望的类型（泛型的参数、$T 的匿名结构体的字段）：枚举字面量，只在编译期有（同 Zig；ORM 的 query.one(Company, .{ .from = .company_id })）
    if (t == null or t.data == .enum_literal) {
        if (!field_word(b, n, name))
            bare_name(b, n, name, "a name, for compile time only: whoever takes it says what it stands for");
        return mk(b, b.tt().enum_literal_t, n.span, .{ .str = name });
    }
    if (t.data == .error_) { // 期望的类型出错了（另一边查不出来：#type_kind(f.type) == .optional）：不再报，照样登记
        bare_name(b, n, name, "its type isn't known here");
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
    // switch (a.compare(b)) { .lt => … }：谁在前在别的语言是枚举
    const order = t.is_int() and name in .{ "lt", "gt", "eq", "less", "greater", "equal", "Less", "Greater", "Equal" };
    const how = if (order) ": which one comes first is a number, 'a.compare(b)' is below 0, 0 or above 0 ('if (c < 0) … else if (c > 0) … else …')"
        else if (t.data is .slice s and s.elem == b.tt().u8_t()) fmt.alloc_print(
            b.al(), $": text is written in quotes, '\"{name}\"'"
        )
        else "";
    if (!is_err(t)) rep(b, "S002", n.span, $"'.{name}' is an enum member, but {tname(b, t)} is expected{how}");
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
    if (name == "empty" or name == "init" or name == "default" or name == "new") { // Zig 的 .empty：空的怎么写照这个类型说
        const made = if (all_defaults(t)) ".{}" else if (method_of(b.x.c.w, t, "init") != null) ".init(a)" else "";
        if (made.len != 0) {
            const plain = if (made == ".{}") null else plain_list(b, b.at(n.span)); // 字段的默认值里没有分配器可给
            rep(
                b, "S012", n.span,
                $"{tname(b, t)} has no '{name}': an empty one is '{made}'{if (plain != null) "; a 'RawList(T) = .{}' keeps no allocator, each call is given one ('xs.push(a, x)')" else ""}"
            );
            if (made == ".{}") b.x.c.fix("write '.{}'", b.at(n.span), made);
            if (plain) |at| b.x.c.guess_all("make it a RawList", &.{
                .{ .span = at, .text = "RawList" }, .{ .span = b.at(n.span), .text = ".{}" }
            });
            return error_expr(b, n.span);
        }
    }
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
        bare_name(b, n, name, "a function of the type wanted here, which isn't known", true); // w.fs.sleep(.from_secs(3))，w: $W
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
            if (plain_fields(b, t)) |some| { // Semaphore = .init(4)：开始的样子写在字段里
                rep(b, "S012", n.span, $"{tname(b, t)} has no '{name}': it's made of its fields, '.{{ {some} }}'");
                return null;
            }
            const d = method_of(b.x.c.w, t, "deinit"); // deinit(a)：自己不记着分配器，要用时才给
            const memory = d != null and d.decl.params.len > 1;
            rep(
                b, "S012", n.span,
                $"{tname(b, t)} has no '{name}': it starts empty, '= .{{}};'{if (memory) ", and the calls that need memory take the allocator (put(a, …), deinit(a))" else ""}"
            );
            return null;
        }
        no_maker(b, n, t, name);
        return null;
    }
    return f;
}

// 不多于三个字段、都是数和开关这种的结构体，它的字段写出来：.permits = …；别的是 null（容器里面的东西不是给人写的）
fn plain_fields(b: *Body, t: *const Type) ?[]const u8 {
    const fields = t.data.struct_.fields.items;
    if (fields.len == 0 or fields.len > 3) return null;
    var out: []const u8 = "";
    for f in fields {
        if (!f.ty.is_numeric() and f.ty.data not in .{ .bool_, .enum_ }) return null;
        out = fmt.alloc_print(b.al(), $"{out}{if (out.len == 0) "" else ", "}.{f.name} = …");
    }
    return out;
}

// .ms(5) 没有这个函数：列出造得出这个类型的几个（.from_ms(…)），名字像的说“是不是它”
fn no_maker(b: *Body, n: *ast.Node, t: *Type, name: []const u8) void {
    const at = ast.Span{ .begin = n.span.begin, .end = n.span.begin + name.len as u32 + 1 }; // .ms
    var said: []const u8 = "";
    var like: []const u8 = "";
    var shown: usize = 0;
    for name_of in methods_in_order(b, t) {
        const f = method_of(b.x.c.w, t, name_of) ?? continue;
        const own = f.decl.params.len != 0 and f.decl.params[0].name == "self";
        if (own or f.ty == null or !yields(f.ty.data.function.ret, t) or !(f.unit == b.x.c.unit or f.decl.is_pub))
            continue;
        if (name_of.starts_with("operator")) continue;
        if (like.len == 0 and (name_of.ends_with(name) or name_of.starts_with(name))) like = name_of;
        shown += 1;
        if (shown > 6) continue;
        said = fmt.alloc_print(
            b.al(), $"{said}{if (said.len == 0) "" else ", "}'.{name_of}({if (f.decl.params.len == 0) "" else "…"})'"
        );
    }
    if (spelling.registered(t, name)) |known| { // 别处的叫法（.from_mins 是 .from_minutes）
        rep(b, "S012", at, $"{tname(b, t)} has no function '{name}': it's '.{known}(…)' here");
        return fix(b, fmt.alloc_print(b.al(), $"write '.{known}'"), at, fmt.alloc_print(b.al(), $".{known}"));
    }
    if (like.len == 0) like = spelling.of_member(b.x.c, t, name, true);
    const has = if (shown == 0) spelled_out(b, t)
        else fmt.alloc_print(b.al(), $"; what makes one is {said}{if (shown > 6) " …" else ""}");
    spelling.rep_like(
        b, "S012", at, $"'{tname(b, t)}' has no pub function '{name}' returning {tname(b, t)}{has}", name, like
    );
}

// 没有造它的函数、又是字段都能写的小结构体：“; it's written out, '.{ .value = … }'”
fn spelled_out(b: *Body, t: *Type) []const u8 {
    if (t.data != .struct_ or t.data.struct_.shape == .tuple) return "";
    var need: []const u8 = "";
    var many: usize = 0;
    for f in t.data.struct_.fields.items {
        if (f.default != null or f.late != 0) continue;
        many += 1;
        need = fmt.alloc_print(b.al(), $"{need}{if (many == 1) "" else ", "}.{f.name} = …");
    }
    if (many > 6) return "";
    return if (many == 0) "; every field has a default: '.{}'"
        else fmt.alloc_print(b.al(), $"; it's written out: '.{{ {need} }}'");
}

// 类型的方法（还没造的也算），按写的先后
fn methods_in_order(b: *Body, t: *Type) []const []const u8 {
    const At = struct { name: []const u8, begin: u32 };
    var all: RawList(At) = .{};
    defer all.deinit(b.al());
    for m in t.named().!.methods { all.push(b.al(), .{ .name = m.key, .begin = m.value.decl.name_span.begin }); }
    all.items.sort_by(|x, y| => x.begin < y.begin);
    const out = mem.alloc(b.al(), []const u8, all.items.len);
    for *to, x in out, all.items { to.* = x.name; }
    return out;
}

// 返回（或者就是）这个类型：T、?T、!T
pub fn yields(r: *Type, t: *Type) bool {
    if (r == t) return true;
    if (r.data == .optional) return r.data.optional == t;
    if (r.data == .error_union) return r.data.error_union.payload == t;
    return false;
}

// ---------------------------------------------------------------- 运算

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
    const mixed = b.mix_at == n; // 元组的一格：几支的类型合不成一种时是 A | B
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
    if (known_optional(b, i)) |k| { // if (comptime x) |v| …：同上，只查走得到的那支
        var caps = [_]ast.Capture{i.capture.!.*};
        const cap_types = [_]?*Type{k.elem};
        if (k.value == null) {
            mark_used_in(b, i.then);
            shadow(b, i.then, false, caps[0..], cap_types[0..]);
            const v = check(b, other, expected);
            return if (expected) |t| (if (soft) v else coerce(b, v, t)) else v;
        }
        mark_used_in(b, other);
        shadow_typed(b, other, expected);
        b.push_scope();
        bind_known(b, i.capture.!, k.value, pre);
        const x = check(b, i.then, expected);
        b.pop_scope();
        const v = if (expected) |t| (if (soft) x else coerce(b, x, t)) else x;
        return if (is_err(v.ty) or v.ty.data == .noreturn or is_constant(v)) v else stmt_expr(b, v.ty, n.span, pre, v);
    }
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
    const inner_mixed = mixed and i.then.data in .{ .if_expr, .switch_expr };
    const else_mixed = mixed and other.data in .{ .if_expr, .switch_expr };
    if (soft and has_null) expected = or_null(b, expected.!, mixed);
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
        if (else_mixed) b.mix_at = other;
        y = if_branch(b, cond, false, other, i.else_capture, err, ebk, null, bound);
        if (is_err(y.ty) or (!y.ty.is_untyped() and y.ty.data != .noreturn)) expected = or_null(b, y.ty, mixed);
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected, bound);
    } else {
        // else if (…) (if (…) s else "x")：前一支的类型到里面那个 if 也还只是提示
        if (soft and i.then.data in .{ .if_expr, .switch_expr }) b.only_hint = i.then;
        if (inner_mixed) b.mix_at = i.then;
        x = if_branch(b, cond, true, i.then, i.capture, payload, tb, expected, bound);
        const open = !is_err(x.ty) and (x.ty.is_untyped() or x.ty.data == .noreturn);
        if (expected == null and !open and other.data == .null_lit) expected = or_null(b, x.ty, mixed);
        if (other.data in .{ .if_expr, .switch_expr } and (expected == null or soft)) b.only_hint = other;
        if (else_mixed) b.mix_at = other;
        y = if_branch(
            b, cond, false, other, i.else_capture, err, ebk, if (expected) |t| t else if (open) null else x.ty,
            bound
        );
    }
    if (expected == null) expected = peer_or_choice(b, x.ty, y.ty, mixed)
    else if (soft and has_null) { // 另一支和前一支的类型合成以后再包成可选，null 照它重来
        const v = if (i.then.data == .null_lit) y else x;
        const t = or_null(b, peer_or_choice(b, hint.!, v.ty, mixed) ?? hint.!, mixed);
        if (t != expected) {
            if (i.then.data == .null_lit) x = check(b, i.then, t) else y = check(b, other, t);
        }
        expected = t;
    } else if (soft) {
        for v in [_]*hir.Expr{ x, y } { expected = peer_or_choice(b, expected.!, v.ty, mixed) ?? expected; }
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
    if (i.else_capture != null) y = handled_value(b, i.cond, other.span, ebk, y);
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
    if (x.data is .optional t) {
        if (y.data is .optional u) { // ?[]u8 和 ?[]const u8：里面的只差 const，样子一样
            if (t.data != .slice and t.data != .pointer) return null;
            return b.tt().optional(peer_type(b, t, u) ?? return null);
        }
        return if (peer_type(b, t, y) == t) x else null;
    }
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

// 同 peer_type；元组字面量的一格里（mixed）合不成一种的是 A | B
pub fn peer_or_choice(b: *Body, x: *Type, y: *Type, mixed: bool) ?*Type {
    return peer_type(b, x, y) ?? (if (mixed) either(b.x, x, y) else null);
}

// 同 optional_of；元组的一格里 A | B 加上 null 是 A | B | null，不在外面再套一层
pub fn or_null(b: *Body, t: *Type, mixed: bool) *Type {
    const some = optional_of(b, t);
    return if (mixed and t.data == .union_ and t.data.union_.choice) either(b.x, t, some) ?? some else some;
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
            if (u.operand.data == .typed_init) return typed_literal_addr(b, u.operand, expected, n.span); // &T{ … }
            // &.red、&null、&1 交给 *const T：指着一份只读的常量，同 &.{ … }
            if (u.operand.data in .{ .enum_lit, .null_lit, .int_lit, .float_lit, .bool_lit }) {
                if (expected) |t| {
                    const want = if (t.data is .optional inner) inner else t;
                    if (want.data is .pointer p and p.is_const and !p.many) {
                        const v = expr(b, u.operand, p.elem);
                        return if (is_err(v.ty)) v else static_addr(b, v, n.span);
                    }
                }
            }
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
                // &#splat([4]u8, 1)、&#zero(T)：编译期就知道的，一样指着一份只读的
                if (u.operand.data == .builtin_call and !e.ty.is_untyped() and is_constant(e))
                    return static_addr(b, e, n.span);
                // const b = build(…); 里的 &b、&b.next（类型函数里算好的常量，用的地方直接是它的值）：同上
                if (u.operand.data in .{ .ident, .field, .index }
                        and e.ty.data in .{ .array, .struct_ }
                        and is_constant(e)
                        and !types.comptime_only(e.ty))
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
                // &xs[0..4] 要 *const [4]T：切片当定长数组看是 xs[0..4].*，它有地址
                const sized = if (expected) |want| want.data is .pointer wp and wp.elem.data == .array else false;
                const sliced = e.ty.data == .slice;
                const written = if (sliced and u.operand.data == .slice) text_of(b, e) else "";
                const why = if (sized and sliced)
                    fmt.alloc_print(
                        b.al(),
                        $"a slice seen as an array of a known length is '{if (written.len != 0) written else "xs[0..4]"}.*': take the address of that"
                    )
                    else if (sliced) "a slice points at its items already: drop the '&'"
                    else "only of variables, fields and elements, or of what a call gives";
                rep(b, "S016", u.operand.span, $"can't take the address of this value: {why}");
                if (written.len != 0) {
                    const at = b.at(u.operand.span);
                    if (sized) b.x.c.fix("add '.*'", .{ .unit = at.unit, .begin = at.end, .end = at.end }, ".*")
                    else b.x.c.fix("remove the '&'", b.at(.{ .begin = n.span.begin, .end = u.operand.span.begin }), "");
                }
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
    elems.points_to = escaping_local(arr); // 套着的 &.{ … }：元素指着的也在栈上（S130 看 mem.dupe 抄了谁）
    pre.stmts.push(b.al(), var_stmt(b, lit.span, elems, arr));
    const ptr = mk(b, tt.pointer(arr.ty, false, false, false), at, .{ .addr_of = local_ref(b, elems, at) });
    return stmt_expr(b, slice_t, at, pre, coerce(b, ptr, slice_t));
}

// &.{ … } 落到 *T / *const T 上（传给收指针的参数这类）：要 *const T、值是常量的放只读数据（同切片）；别的在函数的栈上放一个 T、取它的地址，同在这句前面写 `var t: T = .{ … };` 再 `&t`
// （活到所在的块结束；存起来带出函数的照 S031 报）
fn pointer_literal(b: *Body, lit: *ast.Node, ptr_t: *Type, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const p = ptr_t.data.pointer;
    if (p.elem.data == .slice and !p.many) { // got.value ?? &.{}，左边是 ?*const []T：&.{ … } 是切片，不是指着切片的指针
        rep(
            b, "S002", at,
            $"'&.{{ … }}' is a slice, and here it takes a pointer to one ({tname(b, ptr_t)}): read the slice the pointer points at, 'if (p) |x| x.* else &.{{}}'"
        );
        return error_expr(b, at);
    }
    const v = init_value(b, lit, p.elem, lit.data.anon_init);
    if (is_err(v.ty)) return v;
    if (p.is_const and (b.func == null or is_constant(v))) return static_addr(b, v, at); // 全局常量指着的也在只读的段里
    if (b.func == null) {
        rep(
            b, "S016", lit.span,
            $"a global can't point at a temporary it may change: declare the value ('var x: T = .{{ … }};') and use '&x'"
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
// 要的是只读的（*const T、[]const T）、值又是常量：放只读数据，同 &.{ … }——两种写法一个活得久、一个出了函数就没了，
// 塞进字段再交给 list.push 的编译期看不出（2027-01-01 补全里的 .tags = if (old) &[_]Tag{.deprecated} else null 撞到的）
fn typed_literal_addr(b: *Body, lit: *ast.Node, expected: ?*Type, at: ast.Span) *hir.Expr {
    const v = check(b, lit, null);
    if (is_err(v.ty)) return v;
    if (b.func == null) return static_addr(b, v, at); // const names = &[_][]const u8{ … };：指着常量的 *const T
    if (expected) |t| if (reads_only(t) and is_constant(v)) return static_addr(b, v, at);
    return temporary_addr(b, v, false, lit.span, at);
}

// 落在这个类型上的指针只能读它指着的：*const T、[]const T，外面包着 ?、! 的看里面
fn reads_only(t: *Type) bool {
    return switch (t.data) {
        .optional => |x| reads_only(x),
        .error_union => |u| reads_only(u.payload),
        .pointer => |p| p.is_const,
        .slice => |s| s.is_const,
        else => false,
    };
}

// 常量 v 的地址：放进只有一个元素的常量数组（生成时是一个私有的常量全局），指针指着它（同编译期算出来的 *const T）
pub fn static_addr(b: *Body, v: *hir.Expr, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const es = mem.alloc(b.al(), *hir.Expr, 1);
    es[0] = v;
    const arr = mk(b, tt.array(v.ty, 1), at, .{ .array_init = es });
    const cs = mk(b, tt.slice(v.ty, true), at, .{ .const_slice = arr });
    const many = mk(b, tt.pointer(v.ty, true, true, false), at, .{ .cast = .{ .kind = .slice_ptr, .value = cs } });
    return mk(b, tt.pointer(v.ty, true, false, false), at, .{ .cast = .{ .kind = .ptr_cast, .value = many } });
}

// 在函数的栈上放一个临时值、取它的地址（活到所在的块结束）；read_only 给 *const T
pub fn temporary_addr(b: *Body, v: *hir.Expr, read_only: bool, span: ast.Span, at: ast.Span) *hir.Expr {
    const pre = new_block(b, at);
    const tmp = hidden_local(b, "__lit", v.ty, span);
    tmp.is_mut = true;
    pre.stmts.push(b.al(), var_stmt(b, span, tmp, v));
    const addr = mk(b, b.tt().pointer(v.ty, read_only, false, false), at, .{ .addr_of = local_ref(b, tmp, at) });
    return stmt_expr(b, addr.ty, at, pre, addr);
}

// 算出来的值（调用、try、??、两支的 if……）能取临时的地址；字面量、切片不行：多半是写错了（xs[a..b] 本来就是切片，不用 &）
pub fn computed(n: *const ast.Node) bool {
    return switch (n.data) {
        .call, .builtin_call, .try_expr, .catch_expr, .if_expr, .switch_expr, .as_expr, .unwrap_error, .binary => true,
        .field => |f| computed(f.base),
        else => false,
    };
}

// 写法上是字面量（数、.{ … }、取负的、两支都是字面量的 if / switch）
fn literal_like(n: *ast.Node) bool {
    switch (n.data) {
        .int_lit, .float_lit, .char_lit, .anon_init => return true,
        .unary => |u| return literal_like(u.operand),
        .binary => return literal_tree(n), // 1 << 30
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

// 每一支都要看类型才知道是什么的 if / switch（.a、.{ … }、null）
fn bare_branches(n: *ast.Node) bool {
    const needs: Fn(?*ast.Node) bool = |x| => {
        const body = x ?? return false;
        return body.data in .{ .anon_init, .enum_lit, .null_lit } or bare_branches(body);
    };
    return switch (n.data) {
        .if_expr => |x| needs(x.then) and needs(x.otherwise),
        .switch_expr => |x| x.prongs.len != 0 and x.prongs.all(|p| => needs(p.body)),
        else => false
    };
}

/// 60 as u5：字面量放不进那个整数类型。写在算式右边时多半是想转整个的（m / 60 as u5）
pub fn literal_too_big(b: *Body, a: ast.AsExpr) bool {
    const text = if (a.value.data is .int_lit t) t else return false;
    const to = as_type_name(b.ctx(), a.ty) ?? return false;
    if (!to.is_int()) return false;
    const e = int_lit(b, a.value, text);
    return e.data == .int and !fits(e.data.int, to);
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
    // .{ .int = 5 } as Value、null as ?T、undefined as *T；(switch (n) { 1 => .a, else => .b }) as K
    const hinted = value.data in .{ .anon_init, .enum_lit, .null_lit, .undefined_lit }
        or (!numeric and bare_branches(value));
    if (hinted and !is_err(to)) return coerce(b, check(b, value, to), to);
    // f as *fn () void：同存进这个类型的 const；函数是别的样子的，照它自己的取地址，下面再换（C 里函数指针的表常这样放）
    const fn_ptr = to.any_pointer() != null and to.any_pointer().!.elem.data == .function;
    const was = b.recast;
    b.recast = fn_ptr and value.data in .{ .ident, .field };
    const e = check(b, value, if (fn_ptr or (numeric and !typed_branches(value))) to else null);
    b.recast = was;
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
    if (from.data == .bool_ and to.data == .bool_) // distinct bool 和 bool 之间
        return mk(b, to, span, if (e.data is .bool_ v) .{ .bool_ = v } else .{ .cast = .{
            .kind = .reinterpret,
            .value = e
        } });
    if (from.data == .bool_ and to.is_int())
        return mk(b, to, span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
    if (from.data == .bool_ and to.is_float()) { // 同 C 的 (double)b：0 或者 1
        const n = mk(b, b.tt().int_t(8, false, false), span, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
        return mk(b, to, span, .{ .cast = .{ .kind = .int_to_float, .value = n } });
    }
    // 指针之间；可空的也行（表示一样，空的还是空的）：malloc(n) as ?[*]u8。可空的转成不可空的要先判、先 .!
    if (from.any_pointer() != null and to.any_pointer() != null and (from.data == .pointer or to.data == .optional)) {
        const fp = from.any_pointer().!;
        const tp = to.any_pointer().!;
        if (fp.is_const and !tp.is_const) {
            rep(b, "S002", span, $"'as' can't drop const from a pointer; '#const_cast(p)' does");
            return error_expr(b, span);
        }
        if (fp.is_volatile and !tp.is_volatile) {
            rep(b, "S002", span, $"'as' can't drop volatile from a pointer; '#volatile_cast(p)' does");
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
    if (from.is_int() and !b.x.c.w.guessing) if (to.any_pointer() != null) {
        const plain = if (to.data is .optional x) x else to;
        rep(b, "S002", span, $"a pointer from an address is '#ptr_from_int({tname(b, plain)}, n)', not 'as'");
        return error_expr(b, span);
    };
    const c = coerce(b, e, to);
    return if (c.ty == to) c else error_expr(b, span);
}

// [*]T、?[*]T
pub fn row_pointer(t: *const Type) bool {
    return (t.any_pointer() ?? return false).many;
}

// ---------------------------------------------------------------- 字段、下标、切片
