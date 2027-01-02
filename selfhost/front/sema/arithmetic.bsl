//*
算术和拼接：两边合成什么类型、整数能不能不写 as 就算、移位、乘方，字面量之间当场算出来，+ / ++ 拼文字，and / or。
*//

import std.core.mem;
import std.core.fmt;
import std.core.math;
import std.core.text.ascii;
import std.core.collections.{List};
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok, tok_text};
import .hir;
import .types;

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

// "=" * 20、"─" * width（Python 打一条横线）→ $"{"":=<20}"、$"{"":─<{width}}"：一个字、次数是个数或者一个名字的才写得出来。
// star 是乘号；at 是整句在哪
fn rule_line(b: *Body, star: ast.Span) ?Edit {
    const op = b.at(star);
    const src = b.x.c.w.prog.units.items[op.unit].text;
    const left = src[0 .. op.begin as usize].trim_end();
    if (left.len < 3 or left[^1] != '"') return null;
    const open = left[0..^1].last_index_of("\"") ?? return null;
    const mark = left[open + 1 .. left.len - 1];
    if (text_columns(mark) != 1 or mark[0] in "{}\\") return null;
    const after = src[op.end as usize ..];
    const skip = after.len - after.trim_start().len;
    var n: usize = 0;
    var digits = true;
    while (skip + n < after.len and (ascii.is_ident(after[skip + n]) or after[skip + n] == '.')) : (n += 1) {
        digits = digits and ascii.is_digit(after[skip + n]);
    }
    if (n == 0) return null;
    const times = after[skip .. skip + n];
    const end = op.end as usize + skip + n;
    const wide = if (digits) times else fmt.alloc_print(b.al(), $"{{{times}}}"); // 宽度是个变量的写 {…}
    const spec = fmt.alloc_print(b.al(), $"\"\":{mark}<{wide}");
    const at = Span{ .unit = op.unit, .begin = open as u32, .end = end as u32 };
    const hole = open > 0 and src[open - 1] == '{' and src[end] == '}'; // 本来就在 $"…{"─" * n}…" 的洞里：只换洞里的
    return .{ .span = at, .text = if (hole) spec else fmt.alloc_print(b.al(), $"$\"{{{spec}}}\"") };
}

// 有几个字（按码点数）
fn text_columns(s: []const u8) usize {
    var n: usize = 0;
    for c in s { if (c & 0xC0 != 0x80) n += 1; }
    return n;
}

// n + try self.fail(…)、n + return 0：右边走掉了，运算没有结果；左边照样先算
pub fn never_reached(b: *Body, x: *hir.Expr, y: *hir.Expr, span: ast.Span) *hir.Expr {
    const pre = new_block(b, span);
    if (!x.ty.is_untyped()) pre.stmts.push(b.al(), st(b, span, .{ .expr = x }));
    return stmt_expr(b, y.ty, span, pre, y);
}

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
        const how = if (op == .mul) "to repeat text write 's.repeat(a, n)' (it allocates); printing it n times needs no memory, $\"{fmt.repeated(s, n)}\", and a line of dashes is $\"{\"\":-<40}\""
            else "values go into text inside a $\"…\" string: $\"{n} items\"";
        rep(b, "S002", span, $"'{name}' needs {what}, found {tname(b, t)}: {how}");
        if (op == .mul)
            if (rule_line(b, span)) |x| {
                const title = fmt.alloc_print(b.al(), $"write '{x.text}'");
                const before = b.x.c.w.prog.units.items[x.span.unit].text[0 .. x.span.begin as usize].trim_end();
                // 正写在要打出来的地方（洞里、println 里）就是它；别处（const line = "=" * 20）要的可能是留着的一段
                if (!x.text.starts_with("$") or before.ends_with("print(") or before.ends_with("println("))
                    b.x.c.fix(title, x.span, x.text)
                else b.x.c.guess(title, x.span, x.text);
            }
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
        .array, .slice => ": an array is worked on element by element, 'for *x, y in &a, b { x.* += y; }' (numbers that add as one are a '#Vector(4, f32)')",
        else => "",
    };
    const flags = if (t.data == .enum_ and name in .{ "|", "&", "^", "~" })
        ": an enum whose members combine is declared with '@flags' in front"
        else if (t.data == .enum_) ": a member's own number is 'x as u32', and back '(n as Name)'"
        else if (t.data == .enum_literal and name == "|")
        ": a switch takes several values with ',' between them, '.a, .b => …' (members of a '@flags' enum combine where their type is known)"
        else "";
    rep(b, "S002", span, $"'{name}' needs {what}, found {tname(b, t)}{unwrap}{flags}");
    return false;
}

// 普通和复合加减对 [*]T 都按元素计数。只允许能无损落到 usize 的无符号量。
pub fn pointer_offset(b: *Body, node: *ast.Node) *hir.Expr {
    return whole_steps(b, check(b, node, null), node.span);
}

// p - q，两个都是 [*]T：隔几个元素（usize；q 在后面时 debug 档照整数溢出停下）
pub fn apart(b: *Body, p: *hir.Expr, q: *hir.Expr, span: ast.Span) *hir.Expr {
    const usize_t = b.tt().usize_t();
    const at: Fn(*hir.Expr) *hir.Expr = |x| => intrinsic(b, usize_t, span, .int_from_ptr, &.{x});
    const bytes = mk(b, usize_t, span, .{ .binary = .{ .op = .sub, .lhs = at(p), .rhs = at(q) } });
    const one = mk(b, usize_t, span, .{ .size_of = .{ .of = p.ty.data.pointer.elem } });
    return mk(b, usize_t, span, .{ .binary = .{ .op = .div, .lhs = bytes, .rhs = one } });
}

fn whole_steps(b: *Body, amount: *hir.Expr, at: ast.Span) *hir.Expr {
    if (amount.ty.is_untyped() or (amount.ty.is_int() and !amount.ty.data.int.is_signed))
        return coerce(b, amount, b.tt().usize_t());
    if (!is_err(amount.ty))
        rep(b, "S002", at, $"a [*]T moves by an unsigned integer (usize), found {tname(b, amount.ty)}");
    return error_expr(b, at);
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

// 浮点的 ** 的整数指数：最多 32 位（后端按 i32 数，llvm/ops.bsl 的 float_pow）
fn powi_exponent(t: *Type) bool {
    return t.is_int() and (t.data.int.bits < 32 or (t.data.int.bits == 32 and t.data.int.is_signed));
}

// a ** b（syntax.md 第 6.4 节）：整数（指数是无符号整数，平方乘，溢出同 *）、浮点（指数是浮点走 llvm.pow，是整数连乘）、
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
    if (y.ty.data == .untyped_int or powi_exponent(y.ty)) { // 浮点的整数次幂：连乘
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
    // xs ++ .{ 4 }：花括号里的自己没有类型，照另一边装的什么落
    const late = bin.lhs.data == .anon_init and bin.rhs.data != .anon_init;
    const first = joined_side(b, if (late) bin.rhs else bin.lhs, null);
    const second = joined_side(b, if (late) bin.lhs else bin.rhs, one_of(first.ty));
    const x = if (late) second else first;
    const y = if (late) first else second;
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, n.span);
    if (x.data == .str and y.data == .str)
        return mk(b, x.ty, n.span, .{ .str = fmt.alloc_print(b.al(), $"{x.data.str}{y.data.str}") });
    const xs = known_items(b, x);
    const ys = known_items(b, y);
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
        if (x.ty.data == .array and y.ty.data == .array) return all;
        return mk(b, b.tt().slice(ea, true), n.span, .{ .const_slice = all }); // 有一边是切片：结果也是切片，指着只读数据
    }
    if (at_compile_time(b) and types.is_string(x.ty) and types.is_string(y.ty)) {
        const args = mem.dupe(b.al(), *hir.Expr, &.{ x, y });
        return mk(b, b.tt().slice(b.tt().u8_t(), true), n.span, .{ .intrinsic = .{ .op = .join, .args = args } });
    }
    if (at_compile_time(b)) if (one_of(x.ty)) |elem| if (one_of(y.ty) == elem) { // 结构体的一串也一样
        const list = b.tt().slice(elem, true);
        const as_list: Fn(*hir.Expr) *hir.Expr = |e| => if (e.ty.data == .pointer) coerce(b, e, list) else e;
        return intrinsic(b, list, n.span, .join, &.{ as_list(x), as_list(y) });
    }
    // 两个数组，值要跑起来才知道：几个是编译时就定的，不用分配，各写进结果里（同 Zig；2027-01-01，用例 run/join_arrays）
    if (x.ty.data is .array xa) if (y.ty.data is .array ya) if (xa.elem == ya.elem)
        return intrinsic(b, b.tt().array(xa.elem, xa.len + ya.len), n.span, .join, &.{ x, y });
    const texts = types.is_string(x.ty) and types.is_string(y.ty);
    if (texts and computable(b, x) and computable(b, y)) { // "a" ++ name_of(T)：能在编译期算的调用，没说要现在算
        const whole = if (b.joining) |j| j else n;
        rep(
            b, "S002", bin.op_span,
            $"'++' joins what's known when compiling, and a call runs at run time unless it says so: 'comptime {b.x.c.span_text(b.at(whole.span))}'"
        );
        b.x.c.fix(
            "put 'comptime' in front",
            b.at(.{ .begin = whole.span.begin, .end = whole.span.begin }),
            "comptime "
        );
        return error_expr(b, n.span);
    }
    const ex = one_of(x.ty);
    if (!texts and ex != null and ex == one_of(y.ty)) { // 两个切片：多长跑起来才知道，要分配
        rep(
            b, "S002", bin.op_span,
            $"'++' joins text and arrays as long as their types say, found {tname(b, x.ty)} and {tname(b, y.ty)}: both, one after the other, in a new one is '.{{ {n_text(b, bin.lhs.span)}, {n_text(b, bin.rhs.span)} }}.concat(a)'"
        );
        return error_expr(b, n.span);
    }
    rep(
        b, "S002", bin.op_span,
        $"'++' joins strings and arrays known when compiling, found {tname(b, x.ty)} and {tname(b, y.ty)}{joined_text(b, types.is_string(x.ty) and types.is_string(y.ty))}"
    );
    joined_fix(b, types.is_string(x.ty) and types.is_string(y.ty));
    return error_expr(b, n.span);
}

// 已经是常量，或者是一个没有运行时参数、现在就能算出来的调用
fn computable(b: *Body, e: *hir.Expr) bool {
    if (is_constant(e)) return true;
    return e.data == .call and e.data.call.args.len == 0 and ct_eval(b, e, e.span, true) != null;
}

// 编译期跑的代码里（comptime { … }、改 comptime var、类型函数）的插值字符串：查的时候就知道的洞直接是文字，别的跑到才知道，一段段拼
pub fn ct_text(b: *Body, n: *ast.Node, parts: []ast.IStringPart) *hir.Expr {
    const text = b.tt().slice(b.tt().u8_t(), true);
    var all: ?*hir.Expr = null;
    for *part in parts {
        var one = mk(b, text, n.span, .{ .str = part.text });
        if (part.expr) |hole| {
            if (char_in_hole(b, hole, part.spec)) return error_expr(b, n.span);
            const e = ct_value(b, check(b, hole, null));
            if (is_err(e.ty)) return error_expr(b, n.span);
            const ps = parse_spec(b, part) ?? return error_expr(b, n.span);
            if (ps.pattern != null and own_format(b, e.ty) == null) { bad_spec(b, part); return error_expr(b, n.span); }
            var known = List(u8).init(b.al());
            if (hole_text(b, e, ps, part.span, &known)) one.data = .{ .str = known.to_owned_slice() }
            else if (part.spec.len == 0 and types.is_string(e.ty)) one = e
            else if (part.spec.len == 0 and (e.ty.is_int() or e.ty.data == .bool_))
                one = intrinsic(b, text, hole.span, .str_of, &.{e})
            else {
                rep(
                    b, "S019", hole.span,
                    $"in code that runs while compiling, a hole holds text, a whole number or a bool (written plainly, with no ':…' after it), found {tname(b, e.ty)}"
                );
                return error_expr(b, n.span);
            }
        }
        all = if (all) |x| intrinsic(b, text, n.span, .join, &.{ x, one }) else one;
    }
    return all ?? mk(b, text, n.span, .{ .str = "" });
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
    // 手边没有分配器的多半是编译期跑的函数：拼字的那个变量、参数要标 comptime
    const building = if (visible_allocator(b, mem_allocator(b.x.c.w) ?? return "") == null)
        "; a text put together while compiling is a 'comptime var', out of 'comptime' parameters" else "";
    if (text.len == 0 or text.len > 60)
        return fmt.alloc_print(b.al(), $" (at run time it allocates: use fmt.alloc_print or a List{building})");
    return fmt.alloc_print(
        b.al(),
        $": values go inside the text, '$\"{text}\"' (to keep the result, 'fmt.alloc_print(a, $\"…\")'{building})"
    );
}

// 洞里有运行时的值的 $"…" 当值用：手边有分配器就挂上“在它里面造一段”的改法（造出来的谁还，看是不是区的，编辑的人定：只当猜测）
pub fn offer_alloc_print(b: *Body, n: *ast.Node) void {
    if (text_maker(b)) |it| {
        const at = b.at(n.span);
        return b.x.c.fix(
            fmt.alloc_print(b.al(), $"write '{it}.text(…)'"), at,
            fmt.alloc_print(b.al(), $"{it}.text({b.x.c.span_text(at)})")
        );
    }
    const a = visible_allocator(b, mem_allocator(b.x.c.w) ?? return) ?? return;
    const at = b.at(n.span);
    b.x.c.guess(
        fmt.alloc_print(b.al(), $"write 'fmt.alloc_print({a}, …)'"), at,
        fmt.alloc_print(b.al(), $"fmt.alloc_print({a}, {b.x.c.span_text(at)})")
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
    const built = fmt.alloc_print(b.al(), $"fmt.alloc_print({a}, {new})");
    const keeps = before.ends_with("return") or before.ends_with(" ="); // 要留着的：只能从分配器来
    if (keeps) c.fix("build it with fmt.alloc_print", whole, built)
    else c.guess("build it with fmt.alloc_print", whole, built);
}

// 左边是能写的切片时，右边照只读的查：只是比一比（xs == (if (on) "a" else "b")），不管写不写得了
pub fn readable(b: *Body, t: *Type) *Type {
    return if (t.data is .slice s and !s.is_const) b.tt().slice(s.elem, true) else t;
}

// 整个写在 comptime 后面的（comptime base ++ css(…)）：两边的函数调用也现在就算，不用各写一个 comptime
fn joined_side(b: *Body, n: *ast.Node, elem: ?*Type) *hir.Expr {
    const want: ?*Type = if (elem) |t| (if (n.data is .anon_init xs) b.tt().array(t, xs.len) else null) else null;
    const e0 = check(b, n, want);
    const e = ct_joined(b, if (want) |t| coerce(b, e0, t) else e0);
    if (!b.computing or is_constant(e) or is_err(e.ty) or at_compile_time(b)) return e;
    return ct_eval(b, e, b.at(n.span), false) ?? error_expr(b, n.span);
}

// 编译期就知道的数组、指着这样的数组的切片（编译期跑出来的 []const T）里的每一个
fn known_items(b: *Body, e: *hir.Expr) ?[]const *hir.Expr {
    if (text_copied(e)) |s| { // "hour".* ++ #zero([3]u8)：文字拷成的数组
        const each = mem.alloc(b.al(), *hir.Expr, s.len);
        for *to, ch in each, s { to.* = mk_at(b, b.tt().u8_t(), e.span, .{ .int = ch as i512 }); }
        return each;
    }
    if (!is_constant(e)) return null;
    if (e.data is .array_init xs) return xs;
    if (e.data is .const_slice s) if (s.data is .array_init xs) return xs;
    return null;
}

// 全局的初值里 (&table as [*]const u8) + 2：就是 &table[2]，链接时定的地址（同 C 的地址常量）
fn moved_address(b: *Body, x: *hir.Expr, by: *hir.Expr, span: ast.Span) ?*hir.Expr {
    const place = if (x.data is .cast c) (if (c.value.data is .addr_of p) p else return null) else return null;
    const elem = x.ty.data.pointer.elem;
    if (place.ty.data != .array or place.ty.data.array.elem != elem or !hir.static_place(place)) return null;
    const n = hir.const_int(by) ?? return null;
    if (n < 0 or n > place.ty.data.array.len as i512) return null;
    const at = mk(b, elem, span, .{ .index = .{
        .base = place,
        .index = mk(b, b.tt().usize_t(), span, .{ .int = n })
    } });
    const one = mk(b, b.tt().pointer(elem, x.ty.data.pointer.is_const, false, false), span, .{ .addr_of = at });
    return mk(b, x.ty, span, .{ .cast = .{ .kind = .ptr_cast, .value = one } });
}

// "…".* 的文字（array_from 造的样子）
fn text_copied(e: *const hir.Expr) ?[]const u8 {
    const whole = if (e.data is .deref p) p else return null;
    const first = if (whole.data is .cast c) c.value else return null;
    if (first.data is .cast c) if (c.kind == .slice_ptr and c.value.data is .str s) return s;
    return null;
}

// 切片、数组、指着数组的指针里装的是什么
fn one_of(t: *Type) ?*Type {
    return switch (t.data) {
        .slice => |s| s.elem,
        .array => |a| a.elem,
        .pointer => |p| if (!p.many and p.elem.data is .array a) a.elem else null,
        else => null,
    };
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
    if (!is_and) if (named_either_way(b, n, bin)) |e| return e;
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
    warn_same_sides(b, bin, x.ty);
    var y = if (is_err(x.ty) and !is_and) expr(b, bin.rhs, null) else condition_part(b, bin.rhs, pre);
    // comptime A and f(T)：comptime 只管到 A，右边算得出来的也跟着算，写的人就是要挑分支；算不出来的照旧到运行时
    if (k0 != null and starts_comptime(bin.lhs) and !is_err(y.ty) and !is_constant(y))
        y = ct_eval(b, y, y.span, true) ?? y;
    b.facts.items = b.facts.items[0..saved];
    if (is_err(x.ty) and !is_and) return error_expr(b, n.span); // m.get(w) or 0：说过该写 ??，整个不再当 bool 报一遍
    return mk(b, b.tt().bool_t, n.span, .{ .logical = .{ .is_and, .lhs = x, .rhs = y } });
}

fn starts_comptime(n: *const ast.Node) bool {
    return switch (n.data) {
        .comptime_expr => true,
        .binary => |x| x.op in .{ .kw_and, .kw_or } and starts_comptime(x.lhs),
        else => false,
    };
}

// g is .read b or g is .write b：两种里面的是一样的，想用一个名字——那是 switch 的一支写几样
fn named_either_way(b: *Body, n: *ast.Node, bin: ast.Binary) ?*hir.Expr {
    const x = if (bin.lhs.data is .is_bind v) v else return null;
    const y = if (bin.rhs.data is .is_bind v) v else return null;
    if (x.name.name != y.name.name) return null;
    const name = x.name.name;
    const p = x.is.data.binary;
    const q = y.is.data.binary;
    const said = |m: *ast.Node| => b.x.c.span_text(b.at(m.span));
    const both = fmt.alloc_print(
        b.al(), $"'switch ({said(p.lhs)}) {{ {said(p.rhs)}, {said(q.rhs)} => |{name}| …, else => … }}'"
    );
    rep(b, "S002", n.span, $"one name for what either of the two holds is a branch with both in it: {both}");
    bind_capture(b, x.name, null, new_block(b, n.span)); // 名字照样登记，后面不接着报
    return error_expr(b, n.span);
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
pub fn method_as_field(b: *Body, nd: *const types.Named, name: []const u8, name_span: ast.Span) void {
    const known = nd.methods.get(name);
    const inside = if (known != null and known.decl.params.len == 1) "" else "…";
    // C 的联合、位域这些字段在这边是一对方法（info.cbSize = n 也走到这）
    const setter = fmt.alloc_print(b.al(), $"set_{name}");
    const pair = if (nd.methods.get(setter) != null) fmt.alloc_print(b.al(), $" (and it's written with '{setter}(…)')")
        else "";
    rep(b, "S012", name_span, $"'{name}' is a method; call it: '{name}({inside})'{pair}");
    const m = known ?? return;
    if (m.decl.params.len != 1) return;
    const at = b.at(name_span);
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"call it: '{name}()'"),
        .{ .unit = at.unit, .begin = at.end, .end = at.end },
        "()"
    );
}

// a - b << n、1 << n + 1：先算加减（同 C），十有八九不是想的那样（clang 默认也警告）。改法照现在的意思加上括号
fn sum_beside_shift(b: *Body, bin: ast.Binary) void {
    const text = b.x.c.w.prog.units.items[b.x.c.unit].text;
    for side in [_]*ast.Node{ bin.lhs, bin.rhs } {
        const inner = if (side.data is .binary x) x else continue;
        if (!(inner.op in .{ .plus, .minus, .plus_percent, .minus_percent })) continue;
        const at = b.at(side.span);
        if (at.unit != b.x.c.unit) continue;
        // 写了括号的不说：和 << 之间有个收的，或者前面紧挨着一个开的
        const closed = if (side == bin.lhs) text[side.span.end as usize .. bin.op_span.begin as usize].contains(")")
            else text[bin.op_span.end as usize .. side.span.begin as usize].contains("(");
        const own = b.x.c.span_text(at);
        if (closed or own.starts_with("(") and own.ends_with(")")) continue;
        const word = b.x.c.span_text(b.at(bin.op_span));
        warn(
            b, "S123", side.span,
            $"'{b.x.c.span_text(b.at(inner.op_span))}' goes before '{word}': this is '({own})', then '{word}'; write the parentheses you mean"
        );
        fix(
            b, fmt.alloc_print(b.al(), $"write '({own})' (what it means now)"), side.span,
            fmt.alloc_print(b.al(), $"({own})")
        );
        return;
    }
}

pub fn binary(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type) *hir.Expr {
    const k = bin.op;
    if (k == .kw_is) return choice_test(b, n, before_narrowing(check(b, bin.lhs, null)), bin.rhs, .eq);
    if (k == .question2) {
        loose_default(b, bin);
        return coalesce_expr(b, n, bin, expected);
    }
    if (k == .kw_and and names_in(n)) return named_chain(b, n);
    if (k == .kw_and or k == .kw_or) return logical(b, n, bin, null);
    if (cmp_op(k)) |c| return compare(b, n, bin, c);
    if (k == .shl or k == .shr or k == .shl_pipe) {
        const sop: hir.BinOp = if (k == .shl) .shl else if (k == .shl_pipe) .shl_sat else .shr;
        const sname = fmt.alloc_print(b.al(), $"operator{tok_text(k)}");
        sum_beside_shift(b, bin);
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
    if (bin.rhs.data is .as_expr a) if (enum_cast(b, a.ty) or literal_too_big(b, a)) { // i % 3 as Color：as 先结合，成了 i % (3 as Color)
        const all = b.x.c.span_text(b.at(bin.lhs.span.to(a.value.span)));
        const new = fmt.alloc_print(b.al(), $"({all}) as {n_text(b, a.ty.span)}");
        rep(b, "S002", bin.rhs.span, $"'as' binds tighter than '{tok_text(k)}': write '{new}'");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        shadow_expr(b, bin.lhs);
        return error_expr(b, n.span);
    };
    const op = arith_op(k);
    if (op == null) return symbol_binary(b, n, bin); // 比较、逻辑、移位、++、?? 上面都处理了，剩下的是算术和新符号
    // 外面是 ?T、!T 的照 T 落：const m: ?Mode = .read | .run
    const want: ?*Type = if (expected) |t| (switch (t.data) {
        .optional => |x| x, .error_union => |u| u.payload, else => t
    }) else null;
    const hint: ?*Type = if (want) |t| (if (t.is_int() or t.is_float() or flags_enum(t)) t else null) else null;
    const opname = fmt.alloc_print(b.al(), $"operator{tok_text(k)}");
    if (bin.lhs.data == .anon_init) return literal_first(b, n, bin, op, opname, expected);
    // (if (on) 1.1 else 0.5) * k：左边两支都是字面量，先看右边是什么类型、照它落地（单写一个 1.1 * k 本来就行）
    const ahead = if (branches_literal(bin.lhs)) check(b, bin.rhs, hint) else null;
    const beside = if (ahead) |y| (if (y.ty.data is .vector v) v.elem
        else if (y.ty.is_int() or y.ty.is_float()) y.ty else hint)
        else if (hint != null and own_operator(b, bin.lhs, opname)) null else operand_hint(bin.lhs, hint);
    var x = check(b, bin.lhs, beside);
    if (op in .{ .sub, .div, .rem, .band, .bor, .bxor }) warn_same_sides(b, bin, x.ty);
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
        const by = check(b, bin.rhs, null);
        if (op == .sub and by.ty.data is .pointer to and to.many and to.elem == x.ty.data.pointer.elem)
            return apart(b, x, by, n.span);
        const y = whole_steps(b, by, bin.rhs.span);
        if (is_err(y.ty)) return error_expr(b, n.span);
        if (b.func == null and op == .add) if (moved_address(b, x, y, n.span)) |at| return at;
        return mk(b, x.ty, n.span, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
    }
    if (op == .mul and x.ty.data == .array and no_repeat(b, x, bin.rhs, n.span, bin.op_span))
        return error_expr(b, n.span); // [_]u8{0} * 26
    if (!x.ty.is_untyped() and !arith_ok(b, op, x.ty, bin.op_span)) {
        skip_expr(b, bin.rhs); // 左边错了也不查右边：右边用到的变量照样算用过（不连带报“没用过”）
        return error_expr(b, n.span);
    }
    var y = ahead ?? check(b, bin.rhs, if (x.ty.is_untyped()) operand_hint(bin.rhs, hint) else x.ty);
    if (y.ty.data == .vector) return vector_binary(b, op, x, y, n.span, bin.op_span); // 2.0 * v
    if (op_type(y.ty, &.{opname}) != null) return op_binary(b, opname, x, null, y, n.span, bin.op_span); // 2 * v
    if (x.ty.is_decimal() or y.ty.is_decimal()) return decimal_binary(b, op, x, y, n.span, bin.op_span); // 十进制：调 std.core.decimal
    if (x.ty.is_fixed() or y.ty.is_fixed()) return fixed_binary(b, op, x, y, n.span, bin.op_span); // 定点：raw 上的整数运算、smul.fix / sdiv.fix
    if (y.ty.data == .noreturn) return never_reached(b, x, y, n.span);
    if (op == .band) warn_late_mask(b, bin, x, y);
    if (op == .add and types.is_string(y.ty) and !is_err(x.ty)) { // count + " items"
        _ = arith_ok(b, op, y.ty, bin.op_span);
        return error_expr(b, n.span);
    }
    // 200 +% 100：两边都没定类型，回绕要有宽度，照外面要的（7 +% x 照 x，不管外面的 as 是什么）
    if (op in .{ .add_wrap, .sub_wrap, .mul_wrap }
        and x.ty.data == .untyped_int
        and y.ty.data == .untyped_int
        and hint != null
        and hint.is_int()) x = coerce(b, x, hint);
    if (!unify(b, &x, &y, bin.op_span)) return error_expr(b, n.span);
    if (!arith_ok(b, op, x.ty, bin.op_span)) return error_expr(b, n.span);
    if (x.ty.data == .untyped_int) return fold_untyped(b, op, x.data.int, y.data.int, n.span);
    if (x.ty.data == .untyped_float) { // 精确地算（数的类型 ②）
        const p = rat_of(b, x);
        const q = rat_of(b, y);
        if (op == .div and q.is_zero()) {
            const how = if (p.is_zero()) "'math.nan'" else if (p.sign() < 0) "'-math.inf'" else "'math.inf'";
            rep(
                b, "S007", bin.rhs.span,
                $"division by zero: what that would give is written {how} (import std.core.math)"
            );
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

// const n: i64 = (if (c) d1 else d2) - d3：外面要的是相减的结果，左边是有自己运算符的类型（日期、时长……）时不往里传，
// 不然两支都被要求是 i64（2026-12-30，随机对拍撞到的）
fn own_operator(b: *Body, n: *ast.Node, opname: []const u8) bool {
    var x = n;
    while (true) x = switch (x.data) {
        .if_expr => |i| i.then,
        .binary => |y| if (y.op == .question2 or y.op == .kw_catch) y.rhs else break,
        else => break,
    };
    return x != n and op_type(trial_type(b, x), &.{opname}) != null;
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
        .binary => |x| x.op in .{ .plus, .minus, .star, .slash, .percent, .star_star, .shl, .shr, .amp, .pipe, .caret }
            and literal_tree(x.lhs)
            and literal_tree(x.rhs),
        else => false,
    };
}
