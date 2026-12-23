//*
位字段和位标志（syntax.md 第 5.1、7.1 节）：packed struct 的字段、@flags 的一位。
从 exprs.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import basalt.syntax.ast;
import basalt.syntax.lexer.{tok_text};
import .hir;
import .types;
import .spelling;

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
pub fn bits_type(b: *Body, t: *Type) *Type {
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
pub fn to_bits(b: *Body, v0: *hir.Expr, w: *Type) *hir.Expr {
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
pub fn from_bits(b: *Body, x0: *hir.Expr, ft: *Type, off: u32, s: ast.Span) *hir.Expr {
    var x = x0;
    const w = x.ty;
    const tt = b.tt();
    const n = packed_bits(ft);
    if (off != 0) x = bitop(b, w, .shr, x, uconst(b, w, off, s), s);
    if (n < w.data.int.bits) x = bitop(b, w, .band, x, uconst(b, w, low_bits(n), s), s);
    if (ft.data == .bool_)
        return mk(b, tt.bool_t, s, .{ .compare = .{ .op = .ne, .lhs = x, .rhs = uconst(b, w, 0, s) } });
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

pub fn bit_read(b: *Body, base: *hir.Expr, ft: *Type, off: u32, is_flag: bool, s: ast.Span) *hir.Expr {
    const r = from_bits(b, to_bits(b, base, bits_type(b, base.ty)), ft, off, s);
    b.bit_fields.put(b.al(), r, .{ .base, .ty = ft, .off, .is_flag });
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
        rep(
            b, "S009", a.lhs.span,
            $"can't assign to a constant (declare it with 'var', or reach it through a *T pointer)"
        );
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
        blk.stmts.push(b.al(), var_stmt(b, n_span(b, base), l, addr));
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
    blk.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = place, .rhs = bits_back(b, joined, base.ty, s) } }));
    if (blk.stmts.items.len == 1) return blk.stmts.items[0];
    return st(b, s, .{ .block = blk });
}

// packed struct 的字面量：字段按位或起来；都是常量时直接算成一个常量（全局变量的初值要它）
pub fn packed_value(b: *Body, t: *Type, fields: []*hir.Expr, s: ast.Span) *hir.Expr {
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
pub fn flags_value(b: *Body, t: *Type, items: []ast.InitItem, s: ast.Span) *hir.Expr {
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
            spelling.rep_like(
                b, "S012", el.span, $"'{et.named.display}' has no member '{el.data.enum_lit}'", el.data.enum_lit,
                spelling.of_field(t, el.data.enum_lit)
            );
            return error_expr(b, s);
        }
        v |= et.members.items[i].value as i512;
    }
    return mk(b, t, s, .{ .int = v });
}

// 所有成员的位（~a 只留定义了的位）
pub fn all_flags(t: *Type) i512 {
    var all: i512 = 0;
    for m in t.data.enum_.members.items { all |= m.value as i512; }
    return all;
}
