//*
比较：== / != / <，和 null、和带标签的联合的一种、和“几种之一”比，两个可空的比，比较写反了、连着写时的改法。
*//

import .code_index.{
    probing, probe_tags
};
import std.core.mem;
import std.core.fmt;
import std.core.math;
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok};
import .hir;
import .types;
import .spelling;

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

// 逐个比才知道的：向量（每个分量都一样）、数组、元组；按位排的结构体（整个整数比）
fn spread_out(t: *const Type) bool {
    return t.data == .vector or t.data == .array or (t.data == .struct_ and t.data.struct_.structural())
        or (t.data == .union_ and t.data.union_.choice) or packed_struct(t);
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
    const lhs = hoist(b, watched(b, span, if (xo) x else coerce(b, x, payload), "left"), pre, "__left");
    const rhs = hoist(b, watched(b, span, if (xo) coerce(b, y, payload) else y, "right"), pre, "__right");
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
    const lhs = hoist(b, watched(b, span, x, "left"), pre, "__left");
    const rhs = hoist(b, watched(b, span, y, "right"), pre, "__right");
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

pub fn cmp_op(k: Tok) ?hir.CmpOp {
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

pub const op_names = [_][]const u8{ "+", "-", "*", "/", "%", "+%", "-%", "*%", "&", "|", "^", "<<", ">>" };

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

/// p is .a、p == .a，p 是指着联合（枚举、可空值）的指针：问的是它指着的那个，要写 p.*；不是这种给 false
pub fn behind_pointer(b: *Body, lhs: *ast.Node, t: *Type) bool {
    if (t.data != .pointer or t.data.pointer.many) return false;
    const inner = t.data.pointer.elem;
    if (inner.data not in .{ .union_, .enum_, .optional }) return false;
    const text = b.x.c.span_text(b.at(lhs.span));
    rep(b, "S002", lhs.span, $"this is a pointer ({tname(b, t)}): ask about what it points at, '{text}.*'");
    b.x.c.fix("add '.*'", b.at(.{ .begin = lhs.span.end, .end = lhs.span.end }), ".*");
    return true;
}

// is 用在不是联合的东西上：说该写什么。能直接比的（空值、枚举、错误、数）带改法：is 换成 ==、is not 换成 !=
fn not_a_union(b: *Body, n: *ast.Node, t: *Type, item: *ast.Node) void {
    if (behind_pointer(b, n.data.binary.lhs, t)) return;
    if (t.data == .error_union) {
        rep(
            b, "S002", n.span,
            $"a {tname(b, t)} holds a value or an error: take it apart with 'if (x) |v| {{ … }} else |err| {{ … }}' (one error is asked with 'x is error.name')"
        );
        return;
    }
    const compared = switch (t.data) {
        .optional => |x| item.data == .null_lit or (item.data == .enum_lit and x.data == .enum_), // code is .ok，code 是 ?Code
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

pub fn choice_test(b: *Body, n: *ast.Node, value: *hir.Expr, item: *ast.Node, op: hir.CmpOp) *hir.Expr {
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
        const tag = mk_at(b, value.ty.data.union_.tag, value.span, .{ .tag_of = value });
        return mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op, .lhs = tag, .rhs = v } });
    }
    if (value.ty.data == .error_union and item.data == .error_lit) return holds_error(b, n, value, item, op);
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

// parse(s) is error.no_time：出了错、而且就是这个错误（自己定的 2026-12-28；别的错误、没出错都是 false）。只算一次
fn holds_error(b: *Body, n: *ast.Node, value: *hir.Expr, item: *ast.Node, op: hir.CmpOp) *hir.Expr {
    const pre = new_block(b, n.span);
    const r = hoist(b, value, pre, "__result");
    const code = mk_at(b, b.tt().any_error(), value.span, .{ .err_code = r });
    const want = expr(b, item, b.tt().any_error());
    if (is_err(want.ty)) return error_expr(b, n.span);
    const same = mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op = .eq, .lhs = code, .rhs = want } });
    const yes = mk(b, b.tt().bool_t, n.span, .{ .logical = .{
        .is_and = true,
        .lhs = failure_test(b, r),
        .rhs = same
    } });
    const out = if (op == .eq) yes else mk(b, b.tt().bool_t, n.span, .{ .unary = .{ .op = .not, .operand = yes } });
    return if (pre.stmts.items.len == 0) out else with_pre(b, pre, out, n.span);
}

// $"{m}" == "e2e4"：排出来的字和另一边一样不一样（2026-12-30 自己定的）。不拼一个字符串出来：一段段比（std.core.fmt 的 reads）；
// #expect 里先排好存着，没过时两边都打得出来。两边都没有运行时的洞、在编译期跑的代码里：照平常的字符串比，给 null
fn compare_text(b: *Body, n: *ast.Node, bin: ast.Binary, c: hir.CmpOp) ?*hir.Expr {
    const l = bin.lhs.data == .istring;
    const r = bin.rhs.data == .istring;
    if ((!l and !r) or at_compile_time(b)) return null;
    const left = l and !checks_clean(b, bin.lhs);
    const right = r and !checks_clean(b, bin.rhs);
    if (!left and !right) return null;
    const text = b.tt().slice(b.tt().u8_t(), true);
    const w = b.x.c.w;
    const writes = if (std_decl(w, "std.diag.runner", "expect_text")) |s| s.func else null;
    if (b.watch != null and writes != null) {
        const said: Fn(*ast.Node, bool) *hir.Expr = |x, holes| => {
            if (!holes) return expr(b, x, text);
            return paste_call(b, x, writes, null, .{ .callee = x, .args = mem.dupe(b.al(), *ast.Node, &.{x}) }, &.{});
        };
        const x = said(bin.lhs, left);
        const y = said(bin.rhs, right);
        return mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } });
    }
    const reads = (if (std_decl(w, "std.core.fmt.print", "reads")) |s| s.func else null) ?? return null;
    const args = if (left) [2]*ast.Node{ bin.lhs, bin.rhs } else [2]*ast.Node{ bin.rhs, bin.lhs };
    const same = paste_call(b, n, reads, null, .{ .callee = n, .args = mem.dupe(b.al(), *ast.Node, &args) }, &.{});
    const no = mk(b, b.tt().bool_t, n.span, .{ .bool_ = false });
    return if (c == .eq) same else mk(b, b.tt().bool_t, n.span, .{ .compare = .{ .op = .eq, .lhs = same, .rhs = no } });
}

// 一边是切片、另一边是指着一样元素的数组的指针：两边都落成只读的切片；不是这一对的是 null
fn only_read(b: *Body, x: *Type, y: *Type) ?*Type {
    const of: Fn(*Type) ?*Type = |t| => {
        const p = if (t.data is .pointer p) p else return null;
        return if (!p.many and p.elem.data is .array a) a.elem else null;
    };
    if (x.data is .slice s) return if (of(y) == s.elem) b.tt().slice(s.elem, true) else null;
    if (y.data is .slice s) return if (of(x) == s.elem) b.tt().slice(s.elem, true) else null;
    return null;
}

pub fn compare(b: *Body, n: *ast.Node, bin: ast.Binary, c: hir.CmpOp) *hir.Expr {
    const tt = b.tt();
    const eq_ne = c == .eq or c == .ne;
    const failed = error_expr(b, n.span); // 报过了；不能当“假”：成了编译期就知道的条件，后面取的名字不登记
    if (eq_ne and (bin.lhs.data == .null_lit or bin.rhs.data == .null_lit)) { // x == null 就是“没有值”
        const other = if (bin.lhs.data == .null_lit) bin.rhs else bin.lhs;
        const o = before_narrowing(check_optional(b, other));
        if (o.ty.data == .union_ and o.ty.data.union_.choice)
            return choice_test(b, n, o, if (bin.lhs.data == .null_lit) bin.lhs else bin.rhs, c);
        if (o.ty.data != .optional) {
            if (!is_err(o.ty))
                rep(b, "S002", bin.op_span, $"only an optional can be compared with 'null', found {tname(b, o.ty)}");
            return failed;
        }
        const has = mk(b, tt.bool_t, n.span, .{ .opt_has = o });
        // #attr(T, X) == null 这样两边都定了的：编译期就知道，走不到的那支不查（同 #type_kind(T) == .int；2026-12-31）
        if (is_constant(o)) if (ct_eval(b, has, b.at(n.span), true)) |k| if (k.data is .bool_ yes)
            return mk(b, tt.bool_t, n.span, .{ .bool_ = yes == (c == .ne) });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{
            .op = c,
            .lhs = has,
            .rhs = mk(b, tt.bool_t, n.span, .{ .bool_ = false })
        } });
    }
    if (eq_ne) if (compare_text(b, n, bin, c)) |r| return r;
    // .名字 跟着另一边的类型：在左边时先查右边（算的先后照旧是先左后右）
    const swapped = (bin.lhs.data == .enum_lit and bin.rhs.data != .enum_lit)
        or (bin.lhs.data == .error_lit and bin.rhs.data != .error_lit)
        or (branches_literal(bin.lhs) and !branches_literal(bin.rhs) and !literal_tree(bin.rhs)); // (if (on) 1 else 2) < n
    const first = if (swapped) bin.rhs else bin.lhs;
    const second = if (swapped) bin.lhs else bin.rhs;
    var x = check(b, first, null);
    warn_same_sides(b, bin, x.ty);
    if (second.data == .enum_lit and eq_ne and behind_pointer(b, first, x.ty)) return failed;
    if (x.ty.data == .union_ and second.data == .enum_lit and eq_ne) { // s == .none：比标签
        const ut = x.ty.data.union_;
        const name = second.data.enum_lit;
        if (probing(b.x.c, name)) probe_tags(b.x.c, x.ty, &.{}); // LSP 的补全：带载荷的变体也能比标签
        const i = ut.variant_index(name);
        if (i == null) {
            spelling.no_variant(b, second.span, x.ty, name);
            return failed;
        }
        if (name_span_at_end(b, second.span, name)) |at| member_use(b, at, x.ty, name, false);
        const tag_t = ut.tag.!;
        const tag = mk_at(b, tag_t, x.span, .{ .tag_of = x });
        const v = mk(b, tag_t, second.span, .{ .int = tag_t.data.enum_.members.items[i].value as i512 });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = tag, .rhs = v } });
    }
    if (eq_ne and !swapped and packed_struct(x.ty) and !x.ty.named().!.ops.contains("operator==")) { // packed struct：整个整数比
        const v = check(b, second, x.ty);
        if (is_err(v.ty)) return failed;
        if (plain_optional(v.ty) and v.ty.data.optional == x.ty) if (optional_equal(b, c, x, v, n.span)) |r| return r; // T == ?T
        const y = coerce(b, v, x.ty);
        if (is_err(y.ty)) return failed;
        const w = bits_type(b, x.ty);
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = to_bits(b, x, w), .rhs = to_bits(b, y, w) } });
    }
    const opname = cmp_operator_name(c); // 按比较的种类取名，不靠源码里运算符的位置取文本（内建方法展开出来的代码里那个位置不一定在这个文件里：LSP 里会读野指针）
    if (!swapped and x.ty.data == .struct_ and x.ty.data.struct_.structural()) { // 元组：逐个元素比
        const y = check(b, second, x.ty);
        if (is_err(y.ty)) return failed;
        if (eq_ne and plain_optional(y.ty) and y.ty.data.optional == x.ty)
            if (optional_equal(b, c, x, y, n.span)) |r| return r;
        return struct_compare(b, bin.op, x, coerce(b, y, x.ty), n.span, bin.op_span);
    }
    if (eq_ne and !swapped and x.ty.data == .union_ and x.ty.data.union_.choice) { // u64 | []const u8：是同一种、内容一样
        const y = check(b, second, x.ty);
        if (is_err(y.ty)) return failed;
        if (!plain_optional(y.ty)) return array_eq(b, bin.op, x, coerce(b, y, x.ty), n.span, bin.op_span);
        if (optional_equal(b, c, x, y, n.span)) |r| return r;
    }
    const derive_from: []const u8 = if (eq_ne) "operator==" else "operator<";
    if (!swapped and op_type(x.ty, &.{ opname, derive_from }) != null) { // 重载的比较（写了的，或者从 == / < 推出来的）
        const y = if (eq_ne and b.query_cmp == 0 and !needs_type(second)) check(b, second, null) else null;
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
    if (eq_ne and (x.ty.is_optional_pointer() or y.ty.is_optional_pointer())) {
        if (same_target(b, x.ty, y.ty)) |both| return mk(b, tt.bool_t, n.span, .{ .compare = .{
            .op = c, .lhs = coerce(b, x, both), .rhs = coerce(b, y, both)
        } });
    }
    // p < end：[*]T 是一排里的位置，比先后就是比地址（同 C；2026-12-30 自己定的，两个相减早就行）
    if (!eq_ne) if (row_pointer(x.ty) and row_pointer(y.ty) and same_target(b, x.ty, y.ty) != null)
        return mk(b, tt.bool_t, n.span, .{ .compare = .{
            .op = c, .lhs = address_of(b, x, bin.lhs.span), .rhs = address_of(b, y, bin.rhs.span)
        } });
    // 一边是 ?T、另一边是 T（或没定类型的常量）。平常只能比相等：没有值就不等于任何值（同 Zig），!= 正好反过来；
    // 查询的 where 照 SQL：没有值的哪种比较都不成立
    if (b.query_cmp != 0) {
        if (null_lifted(b, c, &x, &y, n.span)) |r| return r;
    } else if (eq_ne) {
        if (optional_equal(b, c, x, y, n.span)) |r| return r;
    }
    if (y.ty.data == .noreturn) return never_reached(b, x, y, n.span);
    if (x.ty.is_decimal() or y.ty.is_decimal()) return decimal_compare(b, c, x, y, n.span, bin.op_span); // 按值比
    if (x.ty.is_fixed() or y.ty.is_fixed()) return fixed_compare(b, c, x, y, n.span, bin.op_span);
    if (eq_ne) if (only_read(b, x.ty, y.ty)) |both| { // []u8 和 *const [4]u8：只是看，两边都按 []const u8
        x = coerce(b, x, both);
        y = coerce(b, y, both);
    };
    if (!unify(b, &x, &y, bin.op_span)) return failed;
    const t = x.ty;
    warn_always(b, bin, c, x, y);
    if (eq_ne and t.data == .meta) { // f.type == i32：类型在编译期比
        if (x.data == .type_value and y.data == .type_value)
            return mk(b, tt.bool_t, n.span, .{ .bool_ = (x.data.type_value == y.data.type_value) == (c == .eq) });
        return mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } }); // 类型函数里 type 的变量：解释器比
    }
    if (eq_ne and t.data == .array) return array_eq(b, bin.op, x, y, n.span, bin.op_span);
    if (t.data == .array) if (array_order(b, bin.op, x, y, n.span)) |r| return r;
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
            and (t.data.pointer.elem.is_int() or t.data.pointer.elem.is_float() or has_order(t.data.pointer.elem));
        const how = if (!eq_ne) (if (types.is_string(t)) ": strings are put in order with 'a.compare(b) < 0' (byte by byte)"
            else if (t.data == .slice) ": which one comes first is 'xs.precedes(ys)' (item by item, a shorter one first)"
            else if (pointed) ": these are pointers; compare what they point at, 'a.* < b.*'"
            else if (t.data == .error_union and t.data.error_union.payload.is_numeric())
                fmt.alloc_print(
                    b.al(),
                    $": it may be an error, take the value out first, '(try {b.x.c.span_text((if (x.ty == t) x else y).span)})'"
                )
            else if (t.data == .optional and t.data.optional.is_numeric())
                fmt.alloc_print(
                    b.al(),
                    $": it may be null, say what to use then, '({b.x.c.span_text((if (x.ty == t) x else y).span)} ?? 0)'"
                )
            else if (t.data == .optional and has_order(t.data.optional))
                fmt.alloc_print(
                    b.al(),
                    $": it may be null, say what to use then, '({b.x.c.span_text((if (x.ty == t) x else y).span)} ?? …)'"
                )
            else if (t.data == .enum_) fmt.alloc_print(
                b.al(),
                $": an enum's members have no order unless it says '@derive(.order)'; or compare their numbers, '{b.x.c.span_text(x.span)} as i32 {cmp_operator_text(c)} {b.x.c.span_text(y.span)} as i32'"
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
        return failed;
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

// 这个类型自己写了怎么比大小（Date、版本号）
fn has_order(t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.ops.contains("operator<");
}
