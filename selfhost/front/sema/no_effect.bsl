//*
写了却不起作用的几种，十有八九是手误：
- 局部变量只写、没人读（S103 的另一句话，body.bsl 的 unused 来问）：最常见的是改了复制出来的那一份，以为改的是原来的；
- 赋给自己（self.x = self.x）、两边是同一段（a.x == a.x、hi - hi、ok and ok）、
  和类型装得下的头一个 / 末一个数比大小（无符号的 i >= 0 一直成立，倒着数的循环停不下来）：S125。
*//

import std.core.fmt;
import basalt.syntax.ast;
import basalt.syntax.lexer.{tok_text};
import .hir;
import .types;

// ---------------------------------------------------------------- 只写不读

/// 查赋值左边的。它整个在一个局部变量自己的存储里（x、x.f、数组 x 的 x[i]）时只算写了它、不算读了
///（x += 1 也是：读出来的又写回自己）；经指针、切片写到的照旧算用了那个指针
pub fn check_target(b: *Body, n: *ast.Node, whole: bool) *hir.Expr {
    const l = written_local(b, n);
    const was = if (l) |x| x.used else false;
    const e = if (whole) check_optional(b, n) else check(b, n, null);
    if (l) |x| if (own_storage(e) == x) {
        x.used = was;
        x.written = true;
    };
    return e;
}

// 左边写着哪个局部变量；下标里又提到它自己（xs[xs[0]] = 1）的不算：那是读
fn written_local(b: *Body, n: *ast.Node) ?*hir.Local {
    return switch (n.data) {
        .ident => |name| b.find_local(name),
        .field => |f| written_local(b, f.base),
        .index => |x| {
            const l = written_local(b, x.base) ?? return null;
            var again = false;
            ast.visit(b.al(), x.index, |i| => { if (i.data is .ident name and name == l.name) again = true; });
            return if (again) null else l;
        },
        else => null,
    };
}

fn own_storage(e: *const hir.Expr) ?*hir.Local {
    return switch (e.data) {
        .local => |l| l,
        .field => |f| if (f.base.ty.data == .pointer) null else own_storage(f.base),
        .index => |x| if (types.elems_inline(x.base.ty)) own_storage(x.base) else null,
        else => null,
    };
}

/// 只写过的：说一声。原来是复制来的，多半以为改的是原来的那个
pub fn warn_only_written(b: *Body, l: *hir.Local) void {
    const how = if (l.copy_of) |e| about_copy(b, l, e)
        else fmt.alloc_print(b.al(), $" (name it '_{l.name}' if that's on purpose)");
    b.x.c.warn("S103", l.span, fmt.alloc_print(b.al(), $"'{l.name}' is written, but nothing reads it{how}"));
}

fn about_copy(b: *Body, l: *hir.Local, e: *hir.Expr) []const u8 {
    const from = b.x.c.span_text(e.span);
    const root = root_of(e);
    const from_var = if (root.data is .local x and !x.is_mut) x else null; // 参数、循环的项：它自己就是一份拷贝
    const how = if (from_var) |x|
        (if (x.is_param) fmt.alloc_print(b.al(), $": to change the caller's, take '{x.name}: *{tname(b, x.ty)}'")
            else if (loop_item(b.x.c, x.span))
                fmt.alloc_print(b.al(), $": to change the elements loop over pointers, 'for *{x.name} in …'")
            else "")
        else if (is_mutable(e)) fmt.alloc_print(
            b.al(), $": to change that one, point at it, 'const {l.name} = &{from};'"
        )
        else "";
    return fmt.alloc_print(b.al(), $"; it's a copy, '{from}' stays as it was{how}");
}

// ---------------------------------------------------------------- S125

// 两段写得一模一样、只取值不做事（没有调用）、里头有名字
fn same_code(b: *Body, x: *ast.Node, y: *ast.Node) bool {
    if (#tag_name(x.data) != #tag_name(y.data)) return false; // 语法报过错、照猜的接着查的：位置一样，不是一样的东西
    const text = b.x.c.span_text(b.at(x.span));
    if (text.len == 0 or text != b.x.c.span_text(b.at(y.span))) return false; // 查询翻出来的节点没有自己的位置
    var named = false;
    var acts = false;
    ast.visit(b.al(), x, |n| => {
        switch (n.data) {
            .ident => named = true,
            .call, .builtin_call, .lambda, .catch_expr, .try_expr => acts = true,
            else => {},
        }
    });
    return named and !acts;
}

/// self.x = self.x：什么都没变
pub fn warn_set_to_itself(b: *Body, a: ast.Assign) void {
    if (!same_code(b, a.lhs, a.rhs)) return;
    warn(b, "S125", a.lhs.span, $"'{b.x.c.span_text(b.at(a.lhs.span))}' is set to itself: nothing changes");
}

/// a.x == a.x、hi - hi、ok and ok：另一边多半该是别的。x 是左边的类型：小数的 x != x、x - x != 0 是在看它是不是
/// NaN、无穷，有自己的运算符的可能是在试那个运算符，都不说（所以只看整数、bool、枚举、指针、切片）
pub fn warn_same_sides(b: *Body, bin: ast.Binary, x: *types.Type) void {
    if (!x.is_int() and !(x.data in .{ .bool_, .enum_, .pointer, .slice }) or !same_code(b, bin.lhs, bin.rhs)) return;
    warn(
        b, "S125", bin.lhs.span.to(bin.rhs.span),
        $"both sides of '{tok_text(bin.op)}' are '{b.x.c.span_text(b.at(bin.lhs.span))}': one of them should be something else"
    );
}

/// port as u8 & 0xff：as 比 & 紧，先转再遮，遮的是满的——放不下的在转的那一步就停了（debug 档）。光是 b & 0xff（b 本来就是 u8）
/// 无害，从别的语言搬过来的代码里很多，不说
pub fn warn_late_mask(b: *Body, bin: ast.Binary, x: *const hir.Expr, y: *const hir.Expr) void {
    const left = bin.lhs.data == .as_expr;
    const cast = if (left) bin.lhs else bin.rhs;
    if (cast.data != .as_expr or !x.ty.is_int() or b.x.env != null) return;
    const mask = hir.const_int(if (left) y else x) ?? return;
    if (mask <= 0 or mask & (mask + 1) != 0 or types.fits(mask + 1, x.ty)) return; // 要正好是这个类型的每一位
    const from = b.x.c.span_text(b.at(cast.data.as_expr.value.span));
    const way = fmt.alloc_print(b.al(), $"#trunc({tname(b, x.ty)}, {from})");
    warn(
        b, "S125", bin.lhs.span.to(bin.rhs.span),
        $"'as' comes before the '&', so '{from}' has to fit {tname(b, x.ty)} already and the mask changes nothing: to keep the low bits, '{way}'"
    );
}

/// 和类型两头的数比大小，结果定了：无符号的 i >= 0、u8 的 c <= 255。泛型里的 T 换一个就不是了，不说
pub fn warn_always(b: *Body, bin: ast.Binary, c: hir.CmpOp, x: *const hir.Expr, y: *const hir.Expr) void {
    const t = x.ty;
    if (!t.is_int() or b.x.env != null) return;
    const right = bin.rhs.data == .int_lit;
    if (right == (bin.lhs.data == .int_lit)) return;
    const v = hir.const_int(if (right) y else x) ?? return;
    // 都照“变量 比 数”看：数在左边的翻过来
    const op: hir.CmpOp = if (right) c else switch (c) {
        .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => c
    };
    const lowest = !types.fits(v - 1, t);
    const highest = !types.fits(v + 1, t);
    const holds = if (lowest and op == .ge or highest and op == .le) true
        else if (lowest and op == .lt or highest and op == .gt) false
        else return;
    const side = if (op == .ge or op == .lt) "below" else "above";
    const down = if (v == 0 and op == .ge) "; to count down, 'while (i > 0) { i -= 1; … }'" else "";
    const shown = b.x.c.span_text(b.at((if (right) bin.lhs else bin.rhs).span));
    warn(
        b, "S125", bin.lhs.span.to(bin.rhs.span),
        $"'{shown}' is {tname(b, t)}, never {side} {v}: this is always {holds}{down}"
    );
}
