//*
十进制 d64 … d512 在检查器里（syntax.md 第 2 节，数的类型 ③）：字面量精确地落地（编译期按位模式算好），运算符、比较、转换、插值
换成调 std.core.decimal 的泛型函数（按值的类型展开：std/core/math/decimal.bsl 的文件尾）。
隐式转只有不丢信息的（用户定的方向，细节自己定的）：窄的十进制 → 宽的；系数装得下每个值的整数类型 → 十进制（d64 的系数 56 位：
收 i8 … i32 / u8 … u32，i64 / u64 要写 as、装不下时停；d128 起收 64 位以内的）；字面量只收精确的（小数位数至多 127、有效数字放得下）。
别的写 as：十进制 ↔ 浮点（经 f64）、十进制 → 整数（向 0 截断）、宽 → 窄（舍入，装不下停）、整数 → 十进制。
*//

import std.core.mem;
import std.core.fmt;
import std.core.math;
import std.core.collections.{List};
import ..syntax.ast;
import .hir;
import .types;
import .body.{Body, mk, mk_at, rep, tname, error_expr, is_err};
import .calls.{fn_instance};
import .ifaces.{std_decl};
import .exprs.{coerce, rat_of};
import .checker.{Span};

const Type = types.Type;

// ---------------------------------------------------------------- 调 std.core.decimal

// std.core.decimal 里叫 name 的泛型函数，前面的类型参数是 tys（from_int(T, v) 的 T），后面的实参是 args：按类型展开、调它
pub fn decimal_call(b: *Body, name: []const u8, tys: []const *Type, args: []const *hir.Expr, at: Span) *hir.Expr {
    const w = b.x.c.w;
    const s = std_decl(w, "std.core.math.decimal", name) orelse {
        b.x.c.err("S004", at, fmt.alloc_print(b.al(), $"decimal arithmetic needs std.core.decimal.{name} (the standard library)").!);
        return mk_at(b, b.tt().error_t, at, .undef);
    };
    const f = s.decl.?.data.fn_decl;
    const np = f.params.len;
    const al = b.al();
    const fixed = mem.alloc(al, ?hir.Value, np).!;
    const checked = mem.alloc(al, ?*hir.Expr, np).!;
    const lams = mem.alloc(al, ?*ast.Node, np).!;
    for (0..np) |k| {
        fixed[k] = if (k < tys.len) hir.Value{ .ty = tys[k] } else null;
        checked[k] = if (k >= tys.len and k - tys.len < args.len) args[k - tys.len] else null;
        lams[k] = null;
    }
    const span = ast.Span{ .begin = at.begin, .end = at.end };
    const inst = fn_instance(b, &w.mods[s.owner], f, null, fixed, checked, lams, span) orelse return mk_at(b, b.tt().error_t, at, .undef);
    const sig = (inst.ty orelse return mk_at(b, b.tt().error_t, at, .undef)).data.function;
    var xs: List(*hir.Expr) = .{};
    for (args, 0..) |x, k| {
        const pi = k; // 实例的参数里类型参数不占位置（同 fn_instance 造的签名）
        if (pi < sig.params.len) xs.push(al, coerce(b, x, sig.params[pi])).!;
    }
    return mk_at(b, sig.ret, at, .{ .call = .{ .callee = inst, .args = xs.to_owned_slice(al).! } });
}

// ---------------------------------------------------------------- 字面量

// 没定类型的常量落到十进制上：要精确（分母只含 2 和 5、小数位数至多 127、系数放得下），按位模式做成常量
pub fn land_decimal(b: *Body, e: *hir.Expr, to: *Type, r: math.RatBig) *hir.Expr {
    const k = to.data.decimal;
    const a = &b.x.c.w.consts;
    // 分母 = 2^p × 5^q × 别的：别的不是 1 就不是有限小数
    var d = r.den;
    var twos: u32 = 0;
    var fives: u32 = 0;
    while (!d.is_odd()) {
        d = d.shr(1);
        twos += 1;
    }
    const five = math.IntBig.init(a, 5 as i64);
    while (true) {
        const qr = d.divmod(five);
        if (!qr.r.is_zero()) break;
        d = qr.q;
        fives += 1;
    }
    if (!(d == 1)) {
        b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant isn't exact in {tname(b, to)} (it has no finite decimal form; convert with 'as' to round)").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    const scale = #max(twos, fives);
    const ten = math.IntBig.init(a, 10 as i64);
    const coef = r.num.abs().mul(ten.pow(scale)).divmod(r.den).q;
    const max = math.IntBig.init(a, 1 as i64).shl(k.coef_bits()).sub(math.IntBig.init(a, 1 as i64));
    if (scale > 127 or coef > max) {
        b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant doesn't fit exactly in {tname(b, to)} (at most {max.digits(10, false).len - 1} significant digits and 127 decimal places)").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    // 位模式：系数 | 小数位数 << (N - 8) | 符号 << (N - 1)；HIR 的整数按 512 位有符号存（u512 的上半部分回绕）
    var bits = coef.add(math.IntBig.init(a, scale).shl(k.coef_bits()));
    if (r.num.neg) bits = bits.add(math.IntBig.init(a, 1 as i64).shl(k.bits() - 1));
    const top = math.IntBig.init(a, 1 as i64).shl(511);
    if (!(bits < top)) bits = bits.sub(top.shl(1));
    return mk_at(b, to, e.span, .{ .int = bits.to(i512).? });
}

// ---------------------------------------------------------------- 隐式转、as

// 整数类型 t 的每个值都放得进 k 的系数
fn int_fits(t: *Type, k: types.DecimalKind) bool {
    const i = t.data.int;
    return (if (i.is_signed) i.bits - 1 else i.bits) <= k.coef_bits();
}

// e 隐式地变成十进制 to（不丢信息的）；不行的给 null（调用方报不匹配）
pub fn to_decimal(b: *Body, e: *hir.Expr, to: *Type) ?*hir.Expr {
    const from = e.ty;
    const k = to.data.decimal;
    if (from.data == .untyped_int or from.data == .untyped_float) {
        if (e.data != .int and e.data != .rat) return null;
        return land_decimal(b, e, to, rat_of(b, e));
    }
    if (from.is_decimal() and from.data.decimal.bits() < k.bits()) return decimal_call(b, "resize", &.{to}, &.{e}, e.span);
    if (from.is_int() and int_fits(from, k)) return decimal_call(b, "from_int", &.{to}, &.{e}, e.span);
    return null;
}

// x as T，有一边是十进制
pub fn decimal_cast(b: *Body, e: *hir.Expr, to: *Type, span: ast.Span) *hir.Expr {
    const from = e.ty;
    const at = b.at(span);
    const tt = b.tt();
    if (to.is_decimal()) {
        if (from.data == .untyped_int or from.data == .untyped_float) return coerce(b, e, to);
        if (from.is_decimal()) return decimal_call(b, "resize", &.{to}, &.{e}, at);
        if (from.is_int()) return decimal_call(b, "from_int", &.{to}, &.{e}, at);
        if (from.is_float()) { // 经 f64（f80 / f128 先舍入成 f64）
            const f = if (from == tt.f64_t()) e else mk_at(b, tt.f64_t(), at, .{ .cast = .{ .kind = .float_resize, .value = e } });
            return decimal_call(b, "from_f64", &.{to}, &.{f}, at);
        }
    } else if (from.is_decimal()) {
        if (to.is_int()) return decimal_call(b, "to_int", &.{to}, &.{e}, at);
        if (to.is_float()) {
            const f = decimal_call(b, "to_f64", &.{}, &.{e}, at);
            return if (to == tt.f64_t()) f else mk_at(b, to, at, .{ .cast = .{ .kind = .float_resize, .value = f } });
        }
    }
    rep(b, "S002", span, $"can't convert {tname(b, from)} to {tname(b, to)}");
    return error_expr(b, span);
}

// ---------------------------------------------------------------- 运算符、比较

// 两边落到同一个十进制类型上：另一边是没定类型的常量、装得下的整数、窄的十进制时变过去
pub fn decimal_pair(b: *Body, x: *hir.Expr, y: *hir.Expr, span: ast.Span) ?[2]*hir.Expr {
    const tx = x.ty;
    const ty = y.ty;
    const t = if (tx.is_decimal() and ty.is_decimal()) (if (tx.data.decimal.bits() >= ty.data.decimal.bits()) tx else ty) else if (tx.is_decimal()) tx else ty;
    const xs: ?*hir.Expr = if (x.ty == t) x else to_decimal(b, x, t);
    const ys: ?*hir.Expr = if (y.ty == t) y else to_decimal(b, y, t);
    if (xs == null or ys == null) {
        const other = if (xs == null) tx else ty;
        const hint = if (other.is_float()) " (convert with 'as': floats and decimals don't mix)" else if (other.is_int()) " (convert with 'as': not every value of it fits)" else "";
        rep(b, "S008", span, $"{tname(b, tx)} and {tname(b, ty)} don't mix{hint}");
        return null;
    }
    if (is_err(xs.?.ty) or is_err(ys.?.ty)) return null;
    return .{ xs.?, ys.? };
}

pub fn decimal_binary(b: *Body, op: hir.BinOp, x: *hir.Expr, y: *hir.Expr, span: ast.Span, op_span: ast.Span) *hir.Expr {
    const name: []const u8 = switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .div => "div",
        .rem => "rem",
        else => {
            rep(b, "S002", op_span, $"this operator doesn't apply to decimals (they have + - * / %)");
            return error_expr(b, span);
        },
    };
    const xy = decimal_pair(b, x, y, op_span) orelse return error_expr(b, span);
    return decimal_call(b, name, &.{}, &.{ xy[0], xy[1] }, b.at(span));
}

pub fn decimal_compare(b: *Body, c: hir.CmpOp, x: *hir.Expr, y: *hir.Expr, span: ast.Span, op_span: ast.Span) *hir.Expr {
    const xy = decimal_pair(b, x, y, op_span) orelse return error_expr(b, span);
    const order = decimal_call(b, "cmp", &.{}, &.{ xy[0], xy[1] }, b.at(span)); // -1 / 0 / 1，按值比（2.50 == 2.5）
    const zero = mk(b, b.tt().int_t(32, true, false), span, .{ .int = 0 });
    return mk(b, b.tt().bool_t, span, .{ .compare = .{ .op = c, .lhs = order, .rhs = zero } });
}

pub fn decimal_negate(b: *Body, x: *hir.Expr, span: ast.Span) *hir.Expr {
    return decimal_call(b, "negate", &.{}, &.{x}, b.at(span));
}
