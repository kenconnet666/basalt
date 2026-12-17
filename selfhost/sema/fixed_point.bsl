//*
二进制定点 #Fixed(T, F)（syntax.md 第 2 节，数的类型 ④）在检查器里：存的是整数 raw（T 类型），值是 raw / 2^F。
+ - 比较 取负、+| -| 是 raw 上的整数运算（溢出同整数：debug 档停）；* / *| 是 LLVM 的 smul.fix / sdiv.fix / smul.fix.sat（无符号的 u…），
向下取整（同 LLVM 在 x86-64 上的展开；编译期求值一样）。字面量舍入到最近的一格（一样近取偶），装不下是 S007；只有字面量隐式地变成定点。
as：整数、浮点、别的定点按 2^F 缩放——变成整数向 0 截断，浮点变成定点同浮点变成整数（向 0 截断、饱和、NaN 是 0），定点之间少了的小数位向 0 截断。
插值调 std.core.math.fixed.write（最短的、读回来一样的十进制）。
*//

import std.core.fmt;
import std.core.math;
import ..syntax.ast;
import .hir;
import .types;
import .checker.{Span};

const Type = types.Type;

// 当整数看（不生成指令）
fn raw_of(b: *Body, e: *hir.Expr) *hir.Expr {
    return mk_at(b, e.ty.data.fixed.int, e.span, .{ .cast = .{ .kind = .reinterpret, .value = e } });
}

fn as_fixed(b: *Body, t: *Type, raw: *hir.Expr, at: Span) *hir.Expr {
    return mk_at(b, t, at, .{ .cast = .{ .kind = .reinterpret, .value = raw } });
}

fn int_const(b: *Body, t: *Type, v: i512, at: Span) *hir.Expr {
    return mk_at(b, t, at, .{ .int = v });
}

// ---------------------------------------------------------------- 字面量

// 没定类型的常量落到定点上：r × 2^F 舍入到整数（就近、一样近取偶），要在 T 的范围里
pub fn land_fixed(b: *Body, e: *hir.Expr, to: *Type, r: math.RatBig) *hir.Expr {
    const f = to.data.fixed;
    const a = &b.x.c.w.consts;
    const scaled = r.num.shl(f.frac);
    const qr = scaled.divmod(r.den); // 向 0 截断
    var q = qr.q;
    const twice = qr.r.abs().shl(1);
    const c = twice.cmp(r.den);
    if (c > 0 or (c == 0 and q.is_odd())) q = if (r.num.neg) q.sub(math.IntBig.init(a, 1 as i64)) else q.add(math.IntBig.init(a, 1 as i64));
    const v = q.to(i512);
    if (v == null or !fits(v.!, f.int)) {
        b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant doesn't fit in {tname(b, to)}").!);
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    return int_const(b, to, v.!, e.span);
}

// 隐式：只有没定类型的常量
pub fn to_fixed(b: *Body, e: *hir.Expr, to: *Type) ?*hir.Expr {
    if (e.ty.data != .untyped_int and e.ty.data != .untyped_float) return null;
    if (e.data != .int and e.data != .rat) return null;
    return land_fixed(b, e, to, rat_of(b, e));
}

// ---------------------------------------------------------------- as

// 2^k 在整数类型 t 里（放不下是 null）
fn pow2_in(b: *Body, t: *Type, k: u32, at: Span) ?*hir.Expr {
    const room = t.data.int.bits - (if (t.data.int.is_signed) 1 else 0);
    if (k >= room) return null;
    return int_const(b, t, (1 as i512) << (k as u9), at);
}

// 2^k 的浮点常量（精确）
fn pow2_float(b: *Body, t: *Type, k: i32, at: Span) *hir.Expr {
    const a = &b.x.c.w.consts;
    const one = math.IntBig.init(a, 1 as i64);
    const r = if (k >= 0) math.RatBig{ .num = one.shl(k as u64), .den = one } else math.RatBig{ .num = one, .den = one.shl((-k) as u64) };
    return coerce(b, rat_expr(b, at, r), t);
}

fn bin(b: *Body, t: *Type, op: hir.BinOp, x: *hir.Expr, y: *hir.Expr, at: Span) *hir.Expr {
    return mk_at(b, t, at, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

fn resize(b: *Body, x: *hir.Expr, to: *Type, at: Span) *hir.Expr {
    if (x.ty == to) return x;
    return mk_at(b, to, at, .{ .cast = .{ .kind = .int_resize, .value = x, .checked = true } });
}

pub fn fixed_cast(b: *Body, e: *hir.Expr, to: *Type, span: ast.Span) *hir.Expr {
    const from = e.ty;
    const at = b.at(span);
    if (to.is_fixed()) {
        const f = to.data.fixed;
        if (from.data == .untyped_int or from.data == .untyped_float) return coerce(b, e, to);
        if (from.is_int()) { // raw = v × 2^F（溢出 debug 档停）
            const w = resize(b, e, f.int, at);
            if (f.frac == 0) return as_fixed(b, to, w, at);
            const k = pow2_in(b, f.int, f.frac, at);
            if (k == null) return too_far(b, from, to, span);
            return as_fixed(b, to, bin(b, f.int, .mul, w, k, at), at);
        }
        if (from.is_float()) { // raw = (v × 2^F) as T：同浮点变成整数（向 0 截断、饱和、NaN 是 0）
            const scaled = bin(b, from, .mul, e, pow2_float(b, from, f.frac as i32, at), at);
            return as_fixed(b, to, mk_at(b, f.int, at, .{ .cast = .{ .kind = .float_to_int, .value = scaled } }), at);
        }
        if (from.is_fixed()) return rescale(b, e, to, span);
    } else if (from.is_fixed()) {
        const f = from.data.fixed;
        const raw = raw_of(b, e);
        if (to.is_int()) { // 向 0 截断：raw / 2^F（整数的除法向 0 截断）
            if (f.frac == 0) return resize(b, raw, to, at);
            const k = pow2_in(b, f.int, f.frac, at);
            if (k == null) return resize(b, int_const(b, f.int, 0, at), to, at); // |值| < 1：都是 0
            return resize(b, bin(b, f.int, .div, raw, k, at), to, at);
        }
        if (to.is_float()) { // raw 变成浮点再乘 2^-F（只在整数变浮点时舍入）
            const fl = mk_at(b, to, at, .{ .cast = .{ .kind = .int_to_float, .value = raw } });
            return bin(b, to, .mul, fl, pow2_float(b, to, -(f.frac as i32), at), at);
        }
    }
    rep(b, "S002", span, $"can't convert {tname(b, from)} to {tname(b, to)}");
    return error_expr(b, span);
}

// 定点之间：多了的小数位乘 2^k，少了的除 2^k（向 0 截断）
fn rescale(b: *Body, e: *hir.Expr, to: *Type, span: ast.Span) *hir.Expr {
    const at = b.at(span);
    const ff = e.ty.data.fixed;
    const tf = to.data.fixed;
    const raw = raw_of(b, e);
    if (tf.frac >= ff.frac) {
        const w = resize(b, raw, tf.int, at);
        if (tf.frac == ff.frac) return as_fixed(b, to, w, at);
        const k = pow2_in(b, tf.int, tf.frac - ff.frac, at);
        if (k == null) return too_far(b, e.ty, to, span);
        return as_fixed(b, to, bin(b, tf.int, .mul, w, k, at), at);
    }
    const k = pow2_in(b, ff.int, ff.frac - tf.frac, at);
    if (k == null) return as_fixed(b, to, int_const(b, tf.int, 0, at), at);
    return as_fixed(b, to, resize(b, bin(b, ff.int, .div, raw, k, at), tf.int, at), at);
}

fn too_far(b: *Body, from: *Type, to: *Type, span: ast.Span) *hir.Expr {
    rep(b, "S002", span, $"converting {tname(b, from)} to {tname(b, to)} scales by more than the integer holds");
    return error_expr(b, span);
}

// ---------------------------------------------------------------- 运算符、比较

// 两边落到同一个定点类型上（另一边只能是没定类型的常量）
fn fixed_pair(b: *Body, x: *hir.Expr, y: *hir.Expr, span: ast.Span) ?[2]*hir.Expr {
    const t = if (x.ty.is_fixed()) x.ty else y.ty;
    const xs: ?*hir.Expr = if (x.ty == t) x else to_fixed(b, x, t);
    const ys: ?*hir.Expr = if (y.ty == t) y else to_fixed(b, y, t);
    if (xs == null or ys == null) {
        rep(b, "S008", span, $"{tname(b, x.ty)} and {tname(b, y.ty)} don't mix (convert with 'as')");
        return null;
    }
    if (is_err(xs.!.ty) or is_err(ys.!.ty)) return null;
    return .{ xs.!, ys.! };
}

pub fn fixed_binary(b: *Body, op: hir.BinOp, x: *hir.Expr, y: *hir.Expr, span: ast.Span, op_span: ast.Span) *hir.Expr {
    const xy = fixed_pair(b, x, y, op_span);
    if (xy == null) return error_expr(b, span);
    const t = xy[0].ty;
    const f = t.data.fixed;
    const at = b.at(span);
    const rx = raw_of(b, xy[0]);
    const ry = raw_of(b, xy[1]);
    switch (op) {
        .add, .sub, .add_sat, .sub_sat, .add_wrap, .sub_wrap => return as_fixed(b, t, bin(b, f.int, op, rx, ry, at), at),
        .mul, .div, .mul_sat => {
            const iop: hir.Intr = if (op == .mul) .mul_fix else if (op == .div) .div_fix else .mul_fix_sat;
            const scale = int_const(b, b.tt().int_t(32, false, false), f.frac, at);
            return as_fixed(b, t, intrinsic(b, f.int, span, iop, &.{ rx, ry, scale }), at);
        },
        else => {
            rep(b, "S002", op_span, $"this operator doesn't apply to {tname(b, t)} (it has + - * /, +| -| *|)");
            return error_expr(b, span);
        },
    }
}

pub fn fixed_compare(b: *Body, c: hir.CmpOp, x: *hir.Expr, y: *hir.Expr, span: ast.Span, op_span: ast.Span) *hir.Expr {
    const xy = fixed_pair(b, x, y, op_span);
    if (xy == null) return error_expr(b, span);
    return mk(b, b.tt().bool_t, span, .{ .compare = .{ .op = c, .lhs = raw_of(b, xy[0]), .rhs = raw_of(b, xy[1]) } });
}

pub fn fixed_negate(b: *Body, x: *hir.Expr, span: ast.Span) *hir.Expr {
    const at = b.at(span);
    return as_fixed(b, x.ty, mk_at(b, x.ty.data.fixed.int, at, .{ .unary = .{ .op = .neg, .operand = raw_of(b, x) } }), at);
}

// #min / #max / #abs：raw 上算（同一个定点类型）
pub fn fixed_minmax(b: *Body, is_min: bool, x: *hir.Expr, y: *hir.Expr, span: ast.Span) *hir.Expr {
    const xy = fixed_pair(b, x, y, span);
    if (xy == null) return error_expr(b, span);
    const t = xy[0].ty;
    return as_fixed(b, t, intrinsic(b, t.data.fixed.int, span, if (is_min) .min else .max, &.{ raw_of(b, xy[0]), raw_of(b, xy[1]) }), b.at(span));
}

pub fn fixed_abs(b: *Body, x: *hir.Expr, span: ast.Span) *hir.Expr {
    return as_fixed(b, x.ty, intrinsic(b, x.ty.data.fixed.int, span, .abs, &.{raw_of(b, x)}), b.at(span));
}

// 插值 {x}：std.core.math.fixed.write(F, w, raw, spec)——这里给出 F 和 raw，调用方接上 w 和 spec
pub fn fixed_write_args(b: *Body, x: *hir.Expr) struct { frac: hir.Value, raw: *hir.Expr } {
    const f = x.ty.data.fixed;
    return .{ .frac = .{ .int = .{ .v = f.frac, .ty = b.tt().int_t(32, false, false) } }, .raw = raw_of(b, x) };
}
