// 原子操作和内存屏障的内建（syntax.md 第 19 节；总表在 builtins.bsl，std.core.atomic 包着它们）

import std.core.atomic.{Order};
import std.core.fmt;
import basalt.syntax.ast;
import .hir;
import .types;

pub fn order_of(b: *Body, n: *ast.Node, builtin_name: []const u8) ?u8 {
    const nm = member_name(b, n, builtin_name);
    for field, i in #fields(Order), [0..) {
        if (field.name == nm) return i as u8;
    }
    const llvm = nm == "monotonic" or nm == "unordered"; // LLVM、Zig 的叫法
    rep(
        b, "S002", n.span,
        $"a memory order is one of .relaxed, .acquire, .release, .acq_rel, .seq_cst (known at compile time){if (llvm) "; '.monotonic' is .relaxed here" else ""}"
    );
    if (llvm) b.x.c.fix("write '.relaxed'", b.at(n.span), ".relaxed");
    return null;
}

// *T：T 是 8 / 16 / 32 / 64 / 128 位的整数、bool、指针、枚举、浮点
pub fn atomic_target(b: *Body, name: []const u8, n: *ast.Node, write: bool) ?*hir.Expr {
    const p = check(b, n, null);
    if (is_err(p.ty)) return null;
    if (p.ty.data != .pointer or p.ty.data.pointer.many) {
        rep(b, "S002", n.span, $"'#{name}' takes a pointer to the value ('&x'), found {tname(b, p.ty)}");
        return null;
    }
    if (write and p.ty.data.pointer.is_const) {
        rep(b, "S009", n.span, $"'#{name}' writes through a const pointer");
        return null;
    }
    const t = p.ty.data.pointer.elem;
    if (!hir.atomic_type(t)) {
        rep(
            b, "S002", n.span,
            $"atomics take integers of 8 / 16 / 32 / 64 / 128 bits, bool, pointers, enums and floats, found {tname(b, t)}"
        );
        return null;
    }
    if (p.data == .addr_of) loosely_placed(b, n, p.data.addr_of, t);
    return p;
}

// 有的目标上 u64 平常按 4 对齐（32 位 x86），u128 按 8（s390x）：原子操作要按自己的大小对齐，没写 @align 的字段、变量排到哪算哪——
// 结构体里别处多了几个字节才露出来（2027-01-02：Child 长大了，JSON-RPC 的请求号在 i686 上没对齐）。给哪个目标编的时候就知道，编译时说
fn loosely_placed(b: *Body, n: *ast.Node, place: *const hir.Expr, t: *Type) void {
    const lay = &b.x.c.w.types.layout;
    const need = types.type_size(lay, t);
    if (types.type_align(lay, t) >= need) return;
    var have = need;
    var at: ?Span = null;
    var what: []const u8 = "";
    switch (place.data) {
        .field => |f| {
            const st = if (f.base.ty.data is .struct_ st) st else return;
            have = types.field_align(lay, st, f.index as usize);
            const own = &st.fields.items[f.index as usize];
            what = own.name;
            at = .{ .unit = st.named.unit, .begin = own.span.begin, .end = own.span.end };
        },
        .local => |l| { have = #max(l.align as u64, types.type_align(lay, t)); what = l.name; at = l.span; },
        .global => |g| { have = #max(g.align as u64, types.type_align(lay, t)); what = g.name; },
        else => return
    }
    if (have >= need) return;
    rep(
        b, "S025", n.span,
        $"'{what}' is only {have}-byte aligned on this target, and an atomic operation on {need} bytes needs {need}: declare it '@align({need}) {what}: {tname(b, t)}'"
    );
    if (at) |s| b.x.c.note(s, "declared here");
}

pub fn bad_order(b: *Body, name: []const u8, n: *ast.Node, why: []const u8) *hir.Expr {
    rep(b, "S002", n.span, $"'#{name}' {why}");
    return error_expr(b, n.span);
}

pub fn on_spin_hint(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    return if (takes(b, n, name, args.len, 0)) intrinsic(b, tt.void_t, s, .spin_hint, &.{}) else error_expr(b, s);
}

pub fn on_fence(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const o = order_of(b, args[0], name) ?? return error_expr(b, s);
    if (o == 0) return bad_order(b, name, args[0], "can't be .relaxed (it would order nothing)");
    return intrinsic(b, tt.void_t, s, .fence, &.{mk(b, b.tt().u8_t(), s, .{ .int = o })});
}

pub fn on_atomic_load(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const p = atomic_target(b, name, args[0], false) ?? return error_expr(b, s);
    const o = order_of(b, args[1], name) ?? return error_expr(b, s);
    if (o == 2 or o == 3) return bad_order(b, name, args[1], "can't be .release or .acq_rel (a load only acquires)");
    return intrinsic(b, p.ty.data.pointer.elem, s, .atomic_load, &.{ p, mk(b, b.tt().u8_t(), s, .{ .int = o }) });
}

pub fn on_atomic_store(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const p = atomic_target(b, name, args[0], true) ?? return error_expr(b, s);
    const v = expr(b, args[1], p.ty.data.pointer.elem);
    if (is_err(v.ty)) return error_expr(b, s);
    const o = order_of(b, args[2], name) ?? return error_expr(b, s);
    if (o == 1 or o == 3) return bad_order(b, name, args[2], "can't be .acquire or .acq_rel (a store only releases)");
    return intrinsic(b, tt.void_t, s, .atomic_store, &.{ p, v, mk(b, b.tt().u8_t(), s, .{ .int = o }) });
}

pub fn on_atomic_rmw(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const p = atomic_target(b, name, args[0], true) ?? return error_expr(b, s);
    const t = p.ty.data.pointer.elem;
    const opn = member_name(b, args[1], name);
    var op: ?u8 = null;
    for field, i in #fields(hir.Rmw), [0..) {
        if (field.name == opn) op = i as u8;
    }
    const k = op;
    if (k == null) {
        rep(
            b, "S002", args[1].span, $"the operation is one of .xchg, .add, .sub, .and_, .or_, .xor, .nand, .min, .max"
        );
        return error_expr(b, s);
    }
    if (!hir.atomic_rmw_valid(k as hir.Rmw, t)) {
        const hint: []const u8 = if (k >= 3 and k <= 6) " (bit operations take integers and bool)" else "";
        return bad_order(b, name, args[1], fmt.alloc_print(b.al(), $"can't .{opn} a {tname(b, t)}{hint}"));
    }
    const v = expr(b, args[2], t);
    if (is_err(v.ty)) return error_expr(b, s);
    const o = order_of(b, args[3], name) ?? return error_expr(b, s);
    return intrinsic(b, t, s, .atomic_rmw, &.{
        p,
        v,
        mk(b, b.tt().u8_t(), s, .{ .int = k }),
        mk(b, b.tt().u8_t(), s, .{ .int = o })
    });
}

pub fn on_atomic_cmpxchg(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const p = atomic_target(b, name, args[0], true) ?? return error_expr(b, s);
    const t = p.ty.data.pointer.elem;
    if (t.is_float())
        return bad_order(b, name, args[0], "compares bits: use an integer of the same size (#bit_cast) for floats");
    const e = expr(b, args[1], t);
    const nv = expr(b, args[2], t);
    if (is_err(e.ty) or is_err(nv.ty)) return error_expr(b, s);
    const o1 = order_of(b, args[3], name) ?? return error_expr(b, s);
    const o2 = order_of(b, args[4], name) ?? return error_expr(b, s);
    if (o2 == 2 or o2 == 3)
        return bad_order(b, name, args[4], "failure order can't be .release or .acq_rel (a failed compare only loads)");
    const weak = mk(b, tt.bool_t, s, .{ .bool_ = name == "atomic_cmpxchg_weak" });
    return intrinsic(b, tt.optional(t), s, .cmpxchg, &.{
        p,
        e,
        nv,
        mk(b, b.tt().u8_t(), s, .{ .int = o1 }),
        mk(b, b.tt().u8_t(), s, .{ .int = o2 }),
        weak
    });
}
