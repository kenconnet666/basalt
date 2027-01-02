// 向量和矩阵的内建（syntax.md 第 6.2、6.3 节；从 builtins.bsl 拆出来）

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{tok_text};
import .hir;
import .types;
import .code_index.{index_builtin};

// 运算符逐个分量（标量广播）、矩阵乘、比较得到 bool 向量、下标和分量（v.x、v.xyz）、as、#where 和向量的内建。
// 矩阵是按列主序的一串分量（同 clang 的 matrix_type）

const max_lanes: u64 = 256;

fn is_matrix(t: *const Type) bool {
    return t.data == .vector and t.data.vector.rows > 0;
}

fn cols_of(v: types.VectorInfo) u32 {
    return if (v.rows > 0) v.len / v.rows else v.len;
}

// 标量广播到每个分量：常量直接做成常量向量（全局变量的初值也能用），别的生成时是 insertelement + shufflevector
pub fn splat_value(b: *Body, x: *hir.Expr, vt: *Type, s: ast.Span) *hir.Expr {
    const n = vt.data.vector.len;
    if (is_constant(x)) {
        const xs = mem.alloc(b.al(), *hir.Expr, n);
        for *e in xs { e.* = x; }
        return mk(b, vt, s, .{ .array_init = xs });
    }
    return intrinsic(b, vt, s, .splat, &.{x});
}

// 和向量一起算的另一边：同样的向量照旧，标量（含没写类型的字面量）落到分量的类型上再广播
pub fn broadcast(b: *Body, x: *hir.Expr, vt: *Type) *hir.Expr {
    if (x.ty == vt or is_err(x.ty)) return x;
    if (x.ty.data == .vector) {
        const ns = tname_pair(b, vt, x.ty);
        rep(b, "S002", n_span(b, x), $"expected {ns[0]}, found {ns[1]}");
        return error_expr(b, n_span(b, x));
    }
    const c = coerce(b, x, vt.data.vector.elem);
    if (is_err(c.ty)) return c;
    return splat_value(b, c, vt, n_span(b, x));
}

// + - * / % 回绕、饱和、位运算、移位：逐个分量算，另一边是标量时广播；矩阵 × 矩阵、矩阵 × 向量、向量 × 矩阵是矩阵乘
pub fn vector_binary(b: *Body, op: hir.BinOp, x0: *hir.Expr, y0: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    var x = x0;
    var y = y0;
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const va = x.ty.data == .vector;
    const vb = y.ty.data == .vector;
    if (op == .mul and va and vb and (is_matrix(x.ty) or is_matrix(y.ty))) return mat_mul(b, x, y, s, op_span);
    const tt = b.tt();
    if (op == .shl or op == .shr or op == .shl_sat) {
        if (!va) {
            rep(
                b, "S002", op_span,
                $"a scalar isn't shifted by a vector; broadcast it first: '#splat({tname(b, y.ty)}, x)'"
            );
            return error_expr(b, s);
        }
        const v = x.ty.data.vector;
        if (!arith_ok(b, op, v.elem, op_span)) return error_expr(b, s);
        // 位数：和左边的分量一样宽的无符号整数——标量广播，或者同样长的无符号整数向量
        const et = v.elem.data.int;
        const at = tt.vector(tt.int_t(et.bits, false, false), v.len, v.rows);
        if (vb) {
            const w = y.ty.data.vector;
            if (w.len != v.len or !w.elem.is_int() or w.elem.data.int.is_signed) {
                rep(
                    b, "S002", n_span(b, y),
                    $"the shift amount of {tname(b, x.ty)} is an unsigned integer or a {tname(b, tt.vector(at.data.vector.elem, v.len, 0))}, found {tname(b, y.ty)}"
                );
                return error_expr(b, s);
            }
            if (y.ty != at) y = mk_at(b, at, y.span, .{ .cast = .{ .kind = .int_resize, .value = y } });
        } else {
            y = shift_amount(b, y, v.elem, op == .shl_sat);
            if (is_err(y.ty)) return error_expr(b, s);
            const ae = at.data.vector.elem;
            if (y.data == .int) {
                y = mk_at(b, ae, y.span, .{ .int = y.data.int });
            } else if (y.ty != ae) {
                y = mk_at(b, ae, y.span, .{ .cast = .{ .kind = .int_resize, .value = y } });
            }
            y = splat_value(b, y, at, n_span(b, y));
        }
        return mk(b, x.ty, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
    }
    const vt = if (va) x.ty else y.ty;
    x = broadcast(b, x, vt);
    y = broadcast(b, y, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const bits = op == .band or op == .bor or op == .bxor;
    const elem = vt.data.vector.elem;
    if (!(bits and elem.data == .bool_) and !arith_ok(b, op, elem, op_span)) return error_expr(b, s);
    return mk(b, vt, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

// 矩阵乘：#Matrix(R, K) × #Matrix(K, C) → #Matrix(R, C)；矩阵 × #Vector(K)（当一列）→ #Vector(R)；#Vector(R)（当一行）× 矩阵 → #Vector(C)
fn mat_mul(b: *Body, x: *hir.Expr, y: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    const va = x.ty.data.vector;
    const vb = y.ty.data.vector;
    const ar: u32 = if (va.rows > 0) va.rows else 1;
    const ak: u32 = if (va.rows > 0) cols_of(va) else va.len;
    const bk: u32 = if (vb.rows > 0) vb.rows else vb.len;
    const bc: u32 = if (vb.rows > 0) cols_of(vb) else 1;
    if (va.elem != vb.elem or ak != bk) {
        const why = if (va.elem != vb.elem) "the element types differ"
            else fmt.alloc_print(b.al(), $"{ak} columns against {bk} rows");
        rep(b, "S002", op_span, $"can't multiply {tname(b, x.ty)} by {tname(b, y.ty)}: {why}");
        return error_expr(b, s);
    }
    const tt = b.tt();
    const rt = if (va.rows > 0 and vb.rows > 0) tt.vector(va.elem, ar * bc, ar)
        else tt.vector(va.elem, if (va.rows > 0) ar else bc, 0);
    return intrinsic(b, rt, s, .mat_mul, &.{ x, y });
}

// 向量的比较：逐个分量比，得到同样长的 bool 向量（掩码）；矩阵不比
pub fn vector_compare(b: *Body, c: hir.CmpOp, x0: *hir.Expr, y0: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    if (is_err(x0.ty) or is_err(y0.ty)) return error_expr(b, s);
    const vt = if (x0.ty.data == .vector) x0.ty else y0.ty;
    const x = broadcast(b, x0, vt);
    const y = broadcast(b, y0, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const eq_ne = c == .eq or c == .ne;
    const elem = vt.data.vector.elem;
    if (is_matrix(vt) or !(elem.is_numeric() or (eq_ne and elem.data == .bool_))) {
        const hint = if (is_matrix(vt)) " (compare its elements, or convert it to a #Vector with 'as')" else "";
        rep(b, "S002", op_span, $"can't compare {tname(b, vt)}{hint}");
        return error_expr(b, s);
    }
    const tt = b.tt();
    return mk(b, tt.vector(tt.bool_t, vt.data.vector.len, 0), s, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } });
}

// as：同样形状的向量之间逐个分量转（规则同标量的 as）；[N]T 和 #Vector(N, T) 互转，元素不一样的先换成自己元素的向量再逐个转；分量一样、个数一样的向量和矩阵互转
pub fn vector_cast(b: *Body, e: *hir.Expr, to: *Type, s: ast.Span) *hir.Expr {
    const from = e.ty;
    if (array_like(to, from) or array_like(from, to))
        return mk(b, to, s, .{ .cast = .{ .kind = .array_vector, .value = e } });
    if (from.data == .vector and to.data == .vector and from.data.vector.len == to.data.vector.len) {
        const vf = from.data.vector;
        const vt = to.data.vector;
        if (vf.elem == vt.elem) return mk(b, to, s, .{ .cast = .{ .kind = .reinterpret, .value = e } });
        if (vf.rows == vt.rows) {
            const fe = vf.elem;
            const te = vt.elem;
            if (fe.is_int() and te.is_int())
                return mk(b, to, s, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(fe, te) } });
            if (fe.is_int() and te.is_float()) return mk(b, to, s, .{ .cast = .{ .kind = .int_to_float, .value = e } });
            if (fe.is_float() and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .float_to_int, .value = e } });
            if (fe.is_float() and te.is_float())
                return mk(b, to, s, .{ .cast = .{ .kind = .float_resize, .value = e } });
            if (fe.data == .bool_ and te.is_int())
                return mk(b, to, s, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
        }
    }
    const tt = b.tt();
    if (from.data == .array and to.data == .vector) { // [4]u8 as #Vector(4, f32)
        const fa = from.data.array;
        if (fa.len == to.data.vector.len and fa.elem != to.data.vector.elem and fa.elem.is_numeric())
            return vector_cast(b, vector_cast(b, e, tt.vector(fa.elem, fa.len as u32, 0), s), to, s);
    }
    if (from.data == .vector and to.data == .array) { // 反过来
        const ta = to.data.array;
        if (ta.len == from.data.vector.len and ta.elem != from.data.vector.elem and ta.elem.is_numeric())
            return vector_cast(b, vector_cast(b, e, tt.vector(ta.elem, ta.len as u32, 0), s), to, s);
    }
    const hint = if (to.data == .vector
        and from.data != .vector
        and from.data != .array) fmt.alloc_print(b.al(), $" (broadcast a scalar with '#splat({tname(b, to)}, x)')")
        else "";
    rep(b, "S002", s, $"can't convert {tname(b, from)} to {tname(b, to)}{hint}");
    return error_expr(b, s);
}

// [N]T 和 #Vector(N, T)：按内存里的样子互转
fn array_like(a: *Type, v: *Type) bool {
    return a.data == .array
        and v.data == .vector
        and a.data.array.len == v.data.vector.len
        and a.data.array.elem == v.data.vector.elem;
}

// v.x、v.xyz、v.wzyx：分量按 x y z w 编号；一个字母是那个分量（是位置，能赋值），几个字母是 shufflevector 出来的新向量（只读）。
// 名字里有别的字母的不是分量：给 null，照旧报没有这个字段
pub fn swizzle(b: *Body, base: *hir.Expr, vt: *Type, name: []const u8, name_span: ast.Span, span: ast.Span) ?*hir.Expr {
    if (name.len == 0 or name.len > 4) return null;
    for ch in name {
        if (ch != 'x' and ch != 'y' and ch != 'z' and ch != 'w') return null;
    }
    const v = vt.data.vector;
    const tt = b.tt();
    const u32_t = tt.int_t(32, false, false);
    const idx = mem.alloc(b.al(), *hir.Expr, name.len);
    for ch, k in name, [0..) {
        const i: u32 = if (ch == 'w') 3 else ch - 'x';
        if (i >= v.len) {
            rep(b, "S012", name_span, $"'{name[k..k + 1]}' is lane {i}, but {tname(b, vt)} has {v.len} lanes");
            return error_expr(b, span);
        }
        idx[k] = mk(b, u32_t, name_span, .{ .int = i });
    }
    const got = if (idx.len == 1) v.elem else tt.vector(v.elem, name.len as u32, 0);
    index_builtin(
        b.x.c,
        b.at(name_span),
        fmt.alloc_print(b.al(), $"{if (idx.len == 1) "lane" else "lanes"} {name}: {tname(b, got)} (of {tname(b, vt)})"),
        .field,
        .{}
    ); // LSP：着色、悬停（没有声明可跳）
    if (idx.len == 1)
        return mk(b, v.elem, span, .{ .index = .{
            .base,
            .index = mk(b, tt.usize_t(), name_span, .{ .int = idx[0].data.int }),
            .checked = false
        } });
    const mask = mk(b, tt.array(u32_t, idx.len), name_span, .{ .array_init = idx });
    return intrinsic(b, got, span, .shuffle, &.{ base, mask });
}

// v[i]：一个分量；矩阵 m[r, c]：第 r 行第 c 列，按列主序是第 c * R + r 个。常量下标编译期查；运行时的 debug 档查
pub fn vector_index(b: *Body, base: *hir.Expr, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    const vt = base.ty;
    const v = vt.data.vector;
    const want: usize = if (v.rows > 0) 2 else 1;
    if (1 + ix.more.len != want) {
        const msg = if (v.rows > 0) "a matrix takes a row and a column: 'm[r, c]'"
            else "a vector takes one index: 'v[i]'";
        rep(b, "S002", n.span, $"{msg}");
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    if (v.rows == 0) {
        const i = lane_index(b, ix.index, v.len, "index", vt);
        if (is_err(i.ty)) return error_expr(b, n.span);
        return mk(b, v.elem, n.span, .{ .index = .{ .base, .index = i, .checked = false } });
    }
    const r = lane_index(b, ix.index, v.rows, "row", vt);
    const c = lane_index(b, ix.more[0], cols_of(v), "column", vt);
    if (is_err(r.ty) or is_err(c.ty)) return error_expr(b, n.span);
    var flat: *hir.Expr = undefined;
    if (const_int(r) != null and const_int(c) != null) {
        flat = mk(b, tt.usize_t(), n.span, .{ .int = const_int(c).! * (v.rows as i512) + const_int(r).! });
    } else {
        const rows = mk(b, tt.usize_t(), n.span, .{ .int = v.rows as i512 });
        const scaled = mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .mul_wrap, .lhs = c, .rhs = rows } });
        flat = mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .add_wrap, .lhs = scaled, .rhs = r } });
    }
    return mk(b, v.elem, n.span, .{ .index = .{ .base, .index = flat, .checked = false } });
}

// 一个下标：常量查范围；运行时的包一层 bounds（debug 档查，值就是它自己）
fn lane_index(b: *Body, node: *ast.Node, limit: u32, what: []const u8, vt: *Type) *hir.Expr {
    const i = usize_index(b, node);
    if (is_err(i.ty)) return i;
    if (const_int(i)) |v| {
        if (v >= limit as i512) {
            rep(b, "S007", node.span, $"{what} {v} is out of bounds for {tname(b, vt)}");
            return error_expr(b, node.span);
        }
        return i;
    }
    const tt = b.tt();
    return intrinsic(b, tt.usize_t(), node.span, .bounds, &.{
        i,
        mk(b, tt.usize_t(), node.span, .{ .int = limit as i512 })
    });
}

// #where (m) { … } else { … }（同 Fortran 的 WHERE）：两个块都跑，块里给向量的赋值只写掩码是 true（else 块里是 false）的分量，
// 就是 v = #select(m, 新的, v)；套着的 #where 和外层的掩码与起来
pub const Mask = struct { local: *hir.Local, ty: *Type };

pub fn where_mask(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    if (args.len < 2 or args.len > 3 or args[1].data != .block or (args.len == 3 and args[2].data != .block)) {
        rep(b, "S002", s, $"'#where' takes a mask and a block: '#where (x < 0) {{ y = -x; }} else {{ y = x; }}'");
        return error_expr(b, s);
    }
    const m = check(b, args[0], null);
    if (is_err(m.ty)) return error_expr(b, s);
    const mt = m.ty;
    if (mt.data != .vector or mt.data.vector.rows > 0 or mt.data.vector.elem.data != .bool_) {
        rep(
            b, "S002", args[0].span,
            $"the mask of '#where' is a bool vector (a comparison of vectors), found {tname(b, mt)}"
        );
        return error_expr(b, s);
    }
    if (b.masks.items.len > 0 and b.masks.items[^1].ty.data.vector.len != mt.data.vector.len) {
        rep(
            b, "S002", args[0].span,
            $"a '#where' inside another works on the same lanes ({b.masks.items[^1].ty.data.vector.len}), found {tname(b, mt)}"
        );
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const cond = hidden_local(b, "__where", mt, s);
    pre.stmts.push(b.al(), var_stmt(b, s, cond, m));
    for blk, k in args[1..], [1..) {
        var mk_e = local_ref(b, cond, s);
        if (k == 2) mk_e = mk(b, mt, s, .{ .unary = .{ .op = .not, .operand = mk_e } });
        if (b.masks.items.len > 0)
            mk_e = mk(b, mt, s, .{ .binary = .{
                .op = .band,
                .lhs = mk_e,
                .rhs = local_ref(b, b.masks.items[^1].local, s)
            } });
        const l = hidden_local(b, if (k == 1) "__where_then" else "__where_else", mt, s);
        pre.stmts.push(b.al(), var_stmt(b, s, l, mk_e));
        b.masks.push(b.al(), .{ .local = l, .ty = mt });
        pre.stmts.push(b.al(), branch(b, blk));
        b.masks.pop();
    }
    return stmt_expr(b, b.tt().void_t, s, pre, mk(b, b.tt().void_t, s, .undef));
}

// #where 的块里的赋值：v = x、v += x 都只写掩码里的分量（v = #select(m, 新的, v)）
pub fn masked_assign(b: *Body, n: *ast.Node, a: ast.Assign, lhs: *hir.Expr) ?*hir.Stmt {
    const top = b.masks.items[^1];
    const lanes = top.ty.data.vector.len;
    const vt = lhs.ty;
    if (vt.data != .vector or vt.data.vector.rows > 0 or vt.data.vector.len != lanes) {
        rep(
            b, "S002", a.lhs.span,
            $"inside '#where' an assignment goes to a vector of {lanes} lanes, found {tname(b, lhs.ty)}"
        );
        return null;
    }
    if (lhs.data != .local and lhs.data != .global and lhs.data != .field) {
        rep(
            b, "S002", a.lhs.span,
            $"inside '#where' assign to a variable or a field (the old value is read back for the lanes that stay)"
        );
        return null;
    }
    var v: *hir.Expr = undefined;
    if (a.op == .eq) {
        v = expr(b, a.rhs, vt);
    } else if (compound_op(a.op)) |op| {
        v = vector_binary(b, op, lhs, check(b, a.rhs, vt), n.span, n.span);
    } else {
        rep(b, "S002", n.span, $"'{tok_text(a.op)}' isn't a compound assignment");
        return null;
    }
    if (is_err(v.ty)) return null;
    const sel = intrinsic(b, vt, n.span, .select, &.{ local_ref(b, top.local, n.span), v, lhs });
    return st(b, n.span, .{ .assign = .{ .lhs, .rhs = sel } });
}

// #bitmask(m)：bool 向量的每个分量一位，第 i 个分量是第 i 位
pub fn on_bitmask(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const m = vec_arg(b, name, args[0], 0) ?? return error_expr(b, s);
    const mv = m.ty.data.vector;
    if (mv.elem.data != .bool_) {
        rep(
            b, "S002", args[0].span, $"'#bitmask' takes a bool vector (a comparison of vectors), found {tname(b, m.ty)}"
        );
        return error_expr(b, s);
    }
    return intrinsic(b, tt.int_t(mv.len, false, false), s, .bitmask, &.{m});
}

// #splat(T, x)：T 的每个分量（元素）都是 x；#splat(x)：这里要什么类型就是什么类型的
pub fn on_splat(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    if (args.len != 1 and args.len != 2) return wrong_count(b, site.n, site.name, args.len, "1 or 2");
    const t = if (args.len == 2) resolve_type(b.ctx(), args[0])
        else site.expected ?? return untyped_fill(b, s, "#splat(x)", "#splat(T, x)");
    if (is_err(t)) return error_expr(b, s);
    if (t.data != .vector and t.data != .array) {
        rep(
            b, "S002", if (args.len == 2) args[0].span else s,
            $"'#splat' takes a #Vector, #Matrix or array type, found {tname(b, t)}"
        );
        return error_expr(b, s);
    }
    if (t.data is .array a) {
        const x = expr(b, args[^1], a.elem);
        if (is_err(x.ty)) return error_expr(b, s);
        if (is_constant(x)) return filled_array(b, x, t, s);
        // 只算一次：先放进一个局部变量
        const blk = new_block(b, s);
        const saved = hidden_local(b, "__fill", a.elem, s);
        blk.stmts.push(b.al(), var_stmt(b, s, saved, x));
        return stmt_expr(b, t, s, blk, filled_array(b, local_ref(b, saved, s), t, s));
    }
    const x = expr(b, args[^1], t.data.vector.elem);
    if (is_err(x.ty)) return error_expr(b, s);
    return splat_value(b, x, t, s);
}

// #load(V, xs[i..])、#load(M, xs, .{ .stride = n })
pub fn on_vec_load(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len < 2 or args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
    const vt = vec_type(b, name, args[0], -1) ?? return error_expr(b, s);
    const src = memory(b, args[1], vt.data.vector.elem, false) ?? return error_expr(b, s);
    var xs: RawList(*hir.Expr) = .{};
    xs.push(b.al(), src);
    xs.push(b.al(), mk(b, tt.u8_t(), s, .{ .int = if (name == "load_aligned") 1 else 0 }));
    if (args.len == 3 and !stride(b, args[2], vt, &xs)) return error_expr(b, s);
    return intrinsic(b, vt, s, .vec_load, xs.to_owned_slice(b.al()));
}

// #store(ys[i..], v)、#store(ys, v, .{ .nontemporal = true })、#store(ys, m, .{ .stride = n })
pub fn on_vec_store(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len < 2 or args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
    const v = vec_arg(b, name, args[1], -1) ?? return error_expr(b, s);
    const vt = v.ty;
    const dst = memory(b, args[0], vt.data.vector.elem, true) ?? return error_expr(b, s);
    // 向量的 .{ .nontemporal = true }：非时序存储，标志放在 aligned 那个常量的第 1 位
    var flags: i512 = if (name == "store_aligned") 1 else 0;
    if (args.len == 3 and !is_matrix(vt)) {
        const o = args[2];
        const ok = o.data == .anon_init
            and o.data.anon_init.len == 1
            and o.data.anon_init[0].name == "nontemporal"
            and o.data.anon_init[0].value.data == .bool_lit;
        if (!ok) {
            rep(
                b, "S010", o.span,
                $"a vector's '#store' option is '.{{ .nontemporal = true }}' (a matrix takes '.{{ .stride = n }}')"
            );
            return error_expr(b, s);
        }
        if (o.data.anon_init[0].value.data.bool_lit) flags |= 2;
    }
    var xs: RawList(*hir.Expr) = .{};
    xs.push(b.al(), dst);
    xs.push(b.al(), v);
    xs.push(b.al(), mk(b, tt.u8_t(), s, .{ .int = flags }));
    if (args.len == 3 and is_matrix(vt) and !stride(b, args[2], vt, &xs)) return error_expr(b, s);
    return intrinsic(b, tt.void_t, s, .vec_store, xs.to_owned_slice(b.al()));
}

// #transpose(m)：R × C → C × R
pub fn on_transpose(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const m = vec_arg(b, name, args[0], 1) ?? return error_expr(b, s);
    const mv = m.ty.data.vector;
    return intrinsic(b, tt.vector(mv.elem, mv.len, cols_of(mv)), s, .transpose, &.{m});
}

// #identity(M)：方阵的单位矩阵（常量）
pub fn on_identity(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const mt = vec_type(b, name, args[0], 1) ?? return error_expr(b, s);
    const mv = mt.data.vector;
    if (mv.rows != cols_of(mv)) {
        rep(b, "S002", args[0].span, $"'#identity' takes a square matrix, found {tname(b, mt)}");
        return error_expr(b, s);
    }
    const es = mem.alloc(b.al(), *hir.Expr, mv.len);
    for c in [0..cols_of(mv)) {
        for r in [0..mv.rows) {
            const one = r == c;
            es[c * mv.rows + r] = if (mv.elem.is_int()) mk(b, mv.elem, s, .{ .int = if (one) 1 else 0 })
                else mk(b, mv.elem, s, .{ .float = if (one) 1.0 else 0.0 });
        }
    }
    return mk(b, mt, s, .{ .array_init = es });
}

// 所有分量合成一个：add / mul / min / max（数），and / or / xor（整数、bool：全部、任一）
pub fn on_reduce(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const op = site.op.!;
    const v = vec_arg(b, name, args[0], -1) ?? return error_expr(b, s);
    const e = v.ty.data.vector.elem;
    const bits = op == .reduce_and or op == .reduce_or or op == .reduce_xor;
    if (if (bits) !(e.is_int() or e.data == .bool_) else !e.is_numeric()) {
        const what = if (bits) "integer or bool" else "number";
        rep(b, "S002", args[0].span, $"'#{name}' takes {what} elements, found {tname(b, v.ty)}");
        return error_expr(b, s);
    }
    return intrinsic(b, e, s, op, &.{v});
}

pub fn wrong_count(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: []const u8) *hir.Expr {
    rep(b, "S010", n.span, $"'#{name}' takes {want} arguments, got {got}");
    return error_expr(b, n.span);
}

// 类型实参：#Vector / #Matrix（matrix：-1 都行、0 只要向量、1 只要矩阵）
fn vec_type(b: *Body, name: []const u8, n: *ast.Node, matrix: i32) ?*Type {
    const t = resolve_type(b.ctx(), n);
    if (t.data == .vector and (matrix < 0 or is_matrix(t) == (matrix == 1))) return t;
    if (!is_err(t)) rep(b, "S002", n.span, $"'#{name}' takes a {vec_what(matrix)} type, found {tname(b, t)}");
    return null;
}

fn vec_arg(b: *Body, name: []const u8, n: *ast.Node, matrix: i32) ?*hir.Expr {
    const e = check(b, n, null);
    if (is_err(e.ty)) return null;
    if (e.ty.data == .vector and (matrix < 0 or is_matrix(e.ty) == (matrix == 1))) return e;
    rep(b, "S002", n.span, $"'#{name}' takes a {vec_what(matrix)}, found {tname(b, e.ty)}");
    return null;
}

fn vec_what(matrix: i32) []const u8 {
    return if (matrix == 1) "#Matrix" else if (matrix == 0) "#Vector" else "#Vector or #Matrix";
}

// 读写的内存：切片（[]T、*[N]T 也行，debug 档查长度够不够）或者 [*]T（不查）
fn memory(b: *Body, n: *ast.Node, elem: *Type, write: bool) ?*hir.Expr {
    const p = check(b, n, null);
    if (is_err(p.ty)) return null;
    if (p.ty.data is .pointer pt) {
        if (pt.many and pt.elem == elem and (!write or !pt.is_const)) return p;
    }
    const sl = coerce(b, p, b.tt().slice(elem, !write));
    return if (is_err(sl.ty)) null else sl;
}

// 矩阵的 .{ .stride = n }：一列 R 个连着，列和列隔 n 个分量（n ≥ R）。编译期就知道的 n 现在查，不然 debug 档查
fn stride(b: *Body, opt: *ast.Node, vt: *Type, out: *RawList(*hir.Expr)) bool {
    const usage = "a matrix's '#load' / '#store' options are '.{ .stride = n }' (elements from one column to the next, at least the row count)";
    const ok = opt.data == .anon_init and opt.data.anon_init.len == 1 and opt.data.anon_init[0].name == "stride";
    if (!is_matrix(vt) or !ok) {
        const msg = if (is_matrix(vt)) usage
            else "only a #Matrix takes '#load' / '#store' options ('.{ .stride = n }')";
        rep(b, "S010", opt.span, $"{msg}");
        return false;
    }
    const value = opt.data.anon_init[0].value;
    const n = expr(b, value, b.tt().usize_t());
    if (is_err(n.ty)) return false;
    const rows = vt.data.vector.rows;
    if (const_int(ct_value(b, n))) |c| {
        if (c < rows as i512) {
            rep(b, "S007", value.span, $"the stride {c} is shorter than a column ({rows} rows)");
            return false;
        }
    }
    out.push(b.al(), n);
    return true;
}

// 带 mask 的读写、按下标散着读写：mask 是 #Vector(N, bool)，是的分量才碰内存；读的时候不是的分量取补的值（不写是 0）
pub fn masked_memory(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const load = name == "masked_load" or name == "gather";
    const scattered = name == "gather" or name == "scatter";
    // masked_load(V, xs, mask[, 补]) / masked_store(ys, v, mask) / gather(V, xs, idx[, mask[, 补]]) / scatter(ys, idx, v[, mask])
    const hi: usize = if (name == "masked_load") 4
        else if (name == "masked_store") 3
        else if (name == "gather") 5
        else 4;
    if (args.len < 3 or args.len > hi) {
        const want = if (hi == 3) "3" else fmt.alloc_print(b.al(), $"3 or {hi}");
        return wrong_count(b, n, name, args.len, want);
    }
    var vt: *Type = undefined;
    var val: ?*hir.Expr = null;
    if (load) {
        vt = vec_type(b, name, args[0], 0) ?? return error_expr(b, s);
    } else {
        val = vec_arg(b, name, args[if (scattered) 2 else 1], 0) ?? return error_expr(b, s);
        vt = val.ty;
    }
    const elem = vt.data.vector.elem;
    if (elem.data == .bool_ or (elem.is_int() and elem.data.int.bits % 8 != 0)) {
        rep(b, "S002", s, $"'#{name}' takes vectors of floats or whole-byte integers, found {tname(b, vt)}");
        return error_expr(b, s);
    }
    const mem_e = memory(b, args[if (load) 1 else 0], elem, !load) ?? return error_expr(b, s);
    var idx: ?*hir.Expr = null;
    if (scattered) {
        const at: usize = if (load) 2 else 1;
        idx = vec_arg(b, name, args[at], 0) ?? return error_expr(b, s);
        const iv = idx.ty.data.vector;
        if (!iv.elem.is_int() or iv.len != vt.data.vector.len) {
            rep(
                b, "S002", args[at].span,
                $"the indices of '#{name}' are a #Vector({vt.data.vector.len}, integer), found {tname(b, idx.ty)}"
            );
            return error_expr(b, s);
        }
    }
    const mask_at: usize = if (scattered) 3 else 2;
    const mt = tt.vector(tt.bool_t, vt.data.vector.len, 0);
    const mask = if (mask_at < args.len) expr(b, args[mask_at], mt)
        else splat_value(b, mk(b, tt.bool_t, s, .{ .bool_ = true }), mt, s);
    if (is_err(mask.ty)) return error_expr(b, s);
    if (!load) {
        if (scattered) return intrinsic(b, tt.void_t, s, .scatter, &.{ mem_e, idx.!, val.!, mask });
        return intrinsic(b, tt.void_t, s, .masked_store, &.{ mem_e, val.!, mask });
    }
    const fill = if (mask_at + 1 < args.len) expr(b, args[mask_at + 1], vt) else zero_value(b, vt, s);
    if (is_err(fill.ty)) return error_expr(b, s);
    if (scattered) return intrinsic(b, vt, s, .gather, &.{ mem_e, idx.!, mask, fill });
    return intrinsic(b, vt, s, .masked_load, &.{ mem_e, mask, fill });
}

// #shuffle(a, .{ 3, 2, 1, 0 }) / #shuffle(a, b, mask)：b 的分量接在 a 后面编号（同 LLVM 的 shufflevector）
pub fn shuffle(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len < 2 or args.len > 3) return wrong_count(b, n, "shuffle", args.len, "2 or 3");
    const a = vec_arg(b, "shuffle", args[0], 0) ?? return error_expr(b, s);
    const vt = a.ty;
    var xs = List(*hir.Expr).init(b.al());
    xs.push(a);
    if (args.len == 3) {
        const c = expr(b, args[1], vt);
        if (is_err(c.ty)) return error_expr(b, s);
        xs.push(c);
    }
    const limit: i512 = (vt.data.vector.len as i512) * (if (args.len == 3) 2 else 1);
    const mn = args[^1];
    const u32_t = tt.int_t(32, false, false);
    var idx = List(*hir.Expr).init(b.al());
    var parts = List(*hir.Expr).init(b.al());
    defer parts.deinit();
    if (mn.data == .anon_init) {
        for it in mn.data.anon_init { parts.push(check(b, it.value, u32_t)); }
    } else {
        const arr = ct_value(b, check(b, mn, null));
        if (arr.data != .array_init) {
            rep(b, "S002", mn.span, $"the mask of '#shuffle' is a constant list of indices: '.{{ 3, 2, 1, 0 }}'");
            return error_expr(b, s);
        }
        for e in arr.data.array_init { parts.push(e); }
    }
    for e in parts.items {
        const at = if (mn.data == .anon_init) n_span(b, e) else mn.span;
        const v = const_int(ct_value(b, e));
        if (v == null) {
            rep(b, "S007", at, $"the indices of '#shuffle' are constants");
            return error_expr(b, s);
        }
        if (v < 0 or v >= limit) {
            rep(b, "S007", at, $"shuffle index {v} is out of range (0..{limit - 1})");
            return error_expr(b, s);
        }
        idx.push(mk(b, u32_t, at, .{ .int = v }));
    }
    if (idx.items.len == 0 or idx.items.len > max_lanes) {
        rep(b, "S007", mn.span, $"'#shuffle' picks 1 to 256 elements");
        return error_expr(b, s);
    }
    const count = idx.items.len;
    xs.push(mk(b, tt.array(u32_t, count), mn.span, .{ .array_init = idx.to_owned_slice() }));
    return intrinsic(b, tt.vector(vt.data.vector.elem, count as u32, 0), s, .shuffle, xs.to_owned_slice());
}

// #select(mask, a, b)：mask 为 true 的分量取 a 的，别的取 b 的（标量广播）
pub fn select(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const m = vec_arg(b, "select", args[0], 0) ?? return error_expr(b, s);
    const mv = m.ty.data.vector;
    if (mv.elem.data != .bool_) {
        rep(
            b, "S002", args[0].span,
            $"the mask of '#select' is a bool vector (a comparison of vectors), found {tname(b, m.ty)}"
        );
        return error_expr(b, s);
    }
    var x = check(b, args[1], null);
    var y = check(b, args[2], null);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    var vt: *Type = undefined;
    if (x.ty.data == .vector) {
        vt = x.ty;
    } else if (y.ty.data == .vector) {
        vt = y.ty;
    } else { // 两边都是标量：照有类型的那边造向量
        const e = if (!x.ty.is_untyped()) x.ty else if (!y.ty.is_untyped()) y.ty else {
            rep(b, "S006", s, $"give one of the literals a type before '#select': '{n_text(b, args[1].span)} as f32'");
            return error_expr(b, s);
        };
        if (!e.is_int() and !e.is_float() and e.data != .bool_) {
            rep(b, "S002", args[1].span, $"'#select' picks integers, floats or bool, found {tname(b, e)}");
            return error_expr(b, s);
        }
        vt = tt.vector(e, mv.len, 0);
    }
    if (is_matrix(vt) or vt.data.vector.len != mv.len) {
        rep(b, "S002", s, $"'#select' needs vectors as long as the mask ({mv.len}), found {tname(b, vt)}");
        return error_expr(b, s);
    }
    x = broadcast(b, x, vt);
    y = broadcast(b, y, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    return intrinsic(b, vt, s, .select, &.{ m, x, y });
}
