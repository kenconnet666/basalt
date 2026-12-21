//*
for 的检查和降级（syntax.md 第 11 节）：区间、切片 / 数组、多个序列一起走、迭代器（next 返回可选值）、编译期展开的 inline for，
循环的属性（@unroll 这些）。从 body.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;

const ForSource = struct {
    seq: ?*hir.Expr = null, // 切片 / 数组（存进隐藏变量的）
    lo: ?*hir.Expr = null, // 区间的起点
    hi: ?*hir.Expr = null, // 区间的终点（不封顶的没有）
    inclusive: bool = false,
    open_left: bool = false,
};

pub fn addr_of(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (e.data == .local) e.data.local.used = true;
    return mk(b, b.tt().pointer_of(.{ .elem = e.ty, .is_const = !is_mutable(e), .many = false, .zero_end = false, .is_volatile = hir.is_volatile(e) }), span, .{ .addr_of = e });
}

// 反射循环（syntax.md 第 16 节）：序列编译期就知道（数组、元组、字符串、#fields(T)、lo..hi）：每个元素把体查一遍、按顺序排开；
// 常量的元素捕获成编译期的常量，不是常量的（长度知道的数组、元组的变量）捕获成取那个元素。break 跳出整个、continue 到下一个
// （用到时才包只转一圈的循环）
fn specialized_for(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    const tt = b.tt();
    const outer = new_block(b, n.span);
    if (f.captures.len != f.operands.len and f.captures.len != 0) {
        rep(b, "S010", n.span, $"for has {f.operands.len} sequences but {f.captures.len} captures");
    }
    const seqs = mem.alloc(b.al(), RawList(*hir.Expr), f.operands.len);
    const open = mem.alloc(b.al(), ?i512, f.operands.len);
    for *x in seqs { x.* = .{}; }
    for *x in open { x.* = null; }
    var count: ?usize = null;
    var ok = true;
    const elem_types = mem.alloc(b.al(), ?*types.Type, f.operands.len); // 各个序列的元素类型（一遍都不转时给捕获用）
    for *x in elem_types { x.* = null; }
    for op, k in f.operands, [0..) {
        if (op.data is .range r) {
            const start = r.lo;
            if (start == null) {
                rep(b, "S002", op.span, $"a loop needs a lower endpoint");
                ok = false;
                continue;
            }
            if (f.operands.len > 1 and (r.open_left or r.inclusive)) {
                rep(b, "S002", op.span, $"a range alongside another sequence must be [lo..hi) or [lo..)");
                ok = false;
                continue;
            }
            const lo = ct_value(b, check(b, start, null));
            const hi: ?*hir.Expr = if (r.hi) |h| ct_value(b, check(b, h, null)) else null;
            const a = const_int(lo);
            const z: ?i512 = if (hi != null) const_int(hi) else null;
            if (a == null or (hi != null and z == null)) {
                if (!is_err(lo.ty) and (hi == null or !is_err(hi.ty))) rep(b, "S019", op.span, $"the range must be known at compile time");
                ok = false;
                continue;
            }
            const t = if (f.operands.len == 1 and !lo.ty.is_untyped()) lo.ty else tt.usize_t();
            elem_types[k] = t;
            if (!t.is_int()) {
                rep(b, "S002", op.span, $"a range needs integers, found {tname(b, t)}");
                ok = false;
                continue;
            }
            if (hi == null) {
                open[k] = a;
                continue;
            }
            var v = a;
            while (v < z.! or (r.inclusive and v == z.!)) {
                if (!r.open_left or v != a) seqs[k].push(b.al(), mk(b, t, op.span, .{ .int = v }));
                if (v == z.!) break;
                v += 1;
            }
        } else {
            const e = check(b, op, null);
            elem_types[k] = switch (e.ty.data) {
                .array => |at| at.elem,
                .slice => |sl| sl.elem,
                else => null,
            };
            if (is_err(e.ty) or !elements_of(b, e, op.span, outer, &seqs[k])) {
                ok = false;
                continue;
            }
        }
        const len = seqs[k].items.len;
        if (count) |c| {
            if (c != len) {
                rep(b, "S010", op.span, $"the sequences of this loop have different lengths ({c} and {len})");
                ok = false;
            }
        } else {
            count = len;
        }
    }
    if (ok and count == null) {
        rep(b, "S002", n.span, $"an unbounded range (lo..) needs a sequence beside it for the length");
        ok = false;
    }
    if (!ok) {
        shadow_loop(b, f.body, f.captures);
        return st(b, n.span, .{ .block = outer });
    }
    const total = count.!;
    for o, k in open, [0..) {
        const from = o ?? continue;
        for i in [0..total) { seqs[k].push(b.al(), mk(b, tt.usize_t(), f.operands[k].span, .{ .int = from + (i as i512) })); }
    }
    if (total == 0) { // 一遍都不转（空的 #fields、占位的类型）：体不查，里面的名字算用过；LSP 照样试查一遍要里面的名字（捕获的类型不知道）
        mark_used_in(b, f.body);
        shadow_loop_typed(b, f.body, f.captures, elem_types);
    }
    const all = new_while(b); // break 的去处
    all.once = true;
    const group = new_block(b, n.span);
    var used_break = false;
    const caps = mem.alloc(b.al(), RawList(*hir.Local), f.captures.len);
    for *x in caps { x.* = .{}; }
    const first_diag = b.x.c.w.diags.items.len;
    for i in [0..total) {
        const iter = new_while(b); // continue 的去处
        iter.once = true;
        const body = new_block(b, f.body.span);
        b.push_scope();
        for *cap, k in f.captures, [0..) {
            if (k >= seqs.len) break;
            if (bind_inline_capture(b, cap, seqs[k].items[i], body)) |l| caps[k].push(b.al(), l);
        }
        b.loops.push(b.al(), .{ .label = f.label, .w = all, .iter });
        const inner = branch(b, f.body);
        const e = b.loops.pop().!;
        b.pop_scope();
        body.stmts.push(b.al(), inner);
        used_break = used_break or e.used_break;
        if (e.used_cont) {
            iter.body = st(b, f.body.span, .{ .block = body });
            group.stmts.push(b.al(), st(b, f.body.span, .{ .while_ = iter }));
        } else {
            group.stmts.push(b.al(), st(b, f.body.span, .{ .block = body }));
        }
    }
    b.x.c.w.dedupe(first_diag); // 同一个错每遍都报的只留一条
    for ls in caps { // 捕获在哪一遍用到就算用到了（编译期的 if 可能只在有的一遍里用）
        var used = false;
        for l in ls.items { used = used or l.used; }
        for l in ls.items { l.used = used; }
    }
    if (used_break) {
        all.body = st(b, n.span, .{ .block = group });
        outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = all }));
    } else {
        outer.stmts.push(b.al(), st(b, n.span, .{ .block = group }));
    }
    return st(b, n.span, .{ .block = outer });
}

// 反射循环 的一个序列拆成元素：常量的数组 / 元组 / 字符串取出各个常量；变量的数组 / 元组（长度知道）存进隐藏变量、按下标取
fn elements_of(b: *Body, e0: *hir.Expr, at: ast.Span, pre: *hir.Block, out: *RawList(*hir.Expr)) bool {
    const tt = b.tt();
    var e = e0;
    if (e.ty.data == .pointer and !e.ty.data.pointer.many and e.ty.data.pointer.elem.data == .array) e = mk_at(b, e.ty.data.pointer.elem, e.span, .{ .deref = e });
    e = ct_value(b, e);
    const t = e.ty;
    switch (e.data) {
        .str => |s| {
            for ch in s { out.push(b.al(), mk(b, tt.u8_t(), at, .{ .int = ch })); }
            return true;
        },
        .array_init => |xs| {
            if (is_constant(e)) {
                out.append_slice(b.al(), xs);
                return true;
            }
        },
        .const_slice => |arr| { // 编译期算出来的切片（plan.params）
            out.append_slice(b.al(), arr.data.array_init);
            return true;
        },
        .struct_init => |xs| {
            if (t.data == .struct_ and t.data.struct_.shape == .tuple and is_constant(e)) {
                out.append_slice(b.al(), xs);
                return true;
            }
        },
        else => {},
    }
    if (t.data == .array) {
        const base = hoist(b, e, pre, "__seq");
        for i in [0..t.data.array.len) { out.push(b.al(), mk(b, t.data.array.elem, at, .{ .index = .{ .base, .index = mk(b, tt.usize_t(), at, .{ .int = i as i512 }), .checked = false } })); }
        return true;
    }
    if (t.data == .struct_ and t.data.struct_.shape == .tuple) {
        const base = hoist(b, e, pre, "__seq");
        for fd, i in t.data.struct_.fields.items, [0..) { out.push(b.al(), mk(b, fd.ty, at, .{ .field = .{ .base, .index = i as u32 } })); }
        return true;
    }
    rep(b, "S019", at, $"'comptime' needs a sequence of known length (an array, a tuple, a string constant, #fields(T) or [lo..hi)), found {tname(b, t)}");
    return false;
}

// 一遍的捕获：常量登记成编译期的值（用到的地方直接是它，不生成变量），别的照普通的捕获；返回登记的变量（S103 要合并看）
fn bind_inline_capture(b: *Body, c: *ast.Capture, v0: *hir.Expr, into: *hir.Block) ?*hir.Local {
    var v = v0;
    if (c.by_ref) {
        if (!is_place(v)) {
            rep(b, "S016", c.span, $"this element has no address (it's a compile-time constant)");
            return null;
        }
        v = addr_of(b, v, c.span);
    }
    if (c.destructure or c.name == "_" or !is_constant(v) or c.by_ref) {
        bind_capture(b, c, v, into);
        return if (c.destructure or c.name == "_") null else b.find_local(c.name);
    }
    const l = declare_local(b, c.name, c.span, v.ty, false);
    b.ct_values.put(b.al(), l, v);
    return l;
}

fn usize_const(b: *Body, v: i512, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().usize_t(), span, .{ .int = v });
}

// for x, i in xs, [0..) body 拆成：
//   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
// 只有一个区间时下标就是区间的类型：for k in [lo..hi) → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
pub fn for_loop(b: *Body, n: *ast.Node, f: *ast.For) ?*hir.Stmt {
    b.forget_assigned(n);
    if (f.comptime_source) return specialized_for(b, n, f);
    for src in f.operands {
        if (src.data == .builtin_call) {
            const name = src.data.builtin_call.name;
            if (name == "fields" or name == "decls" or name == "parts" or name == "params") return specialized_for(b, n, f);
        }
        if (src.data == .anon_init) return specialized_for(b, n, f);
        if (src.data == .ident) {
            if (b.find_local(src.data.ident)) |l| {
                if (types.comptime_only(l.ty) or (l.ty.data == .struct_ and l.ty.data.struct_.shape == .tuple)) return specialized_for(b, n, f);
            }
        }
    }
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    if (f.operands.len == 1 and f.operands[0].data == .query) return query_for(b, n, f, f.operands[0].data.query);
    const tt = b.tt();
    const outer = new_block(b, n.span);
    b.push_scope();
    if (f.captures.len != f.operands.len and f.captures.len != 0)
        rep(b, "S010", n.span, $"for has {f.operands.len} sequences but {f.captures.len} captures");
    var open_ranges: u32 = 0;
    for op in f.operands {
        if (op.data == .range and op.data.range.hi == null) {
            open_ranges += 1;
            if (open_ranges == 2) rep(b, "S005", op.span, $"a 'for' over several sequences counts with one '[0..)': the only range is one '[0..)'");
        }
    }
    var srcs = List(ForSource).init(b.al());
    defer srcs.deinit();
    defer b.pop_scope();
    var broken = false;
    for op in f.operands {
        var s = ForSource{};
        switch (op.data) {
            .range => |r| {
                const start = r.lo;
                if (start == null) {
                    rep(b, "S002", op.span, $"a loop needs a lower endpoint");
                    broken = true;
                    continue;
                }
                if (f.operands.len > 1 and (r.open_left or r.inclusive)) {
                    rep(b, "S002", op.span, $"a range alongside another sequence must be [lo..hi) or [lo..)");
                    broken = true;
                    continue;
                }
                s.open_left = r.open_left;
                var lo = check(b, start, null);
                var hi: ?*hir.Expr = if (r.hi) |h| check(b, h, null) else null;
                s.inclusive = r.inclusive;
                if (hi != null) {
                    var h = hi;
                    if (!unify(b, &lo, &h, op.span)) {
                        lo = mk(b, tt.error_t, op.span, .undef);
                        h = lo;
                    }
                    hi = h;
                }
                if (lo.ty.data == .untyped_int) {
                    lo = coerce(b, lo, tt.usize_t());
                    if (hi) |h| hi = coerce(b, h, tt.usize_t());
                } else if (!lo.ty.is_int() and !is_err(lo.ty)) {
                    rep(b, "S002", op.span, $"a range needs integers, found {tname(b, lo.ty)}");
                }
                s.lo = lo;
                s.hi = hi;
            },
            .unsupported => |what| {
                b.x.c.unsupported(b.at(op.span), what);
                return null;
            },
            else => {
                var e = check(b, op, null);
                var t = e.ty;
                var base = t;
                if (base.data == .pointer and !base.data.pointer.many) base = base.data.pointer.elem;
                if (f.operands.len == 1 and base.named() != null) { // 迭代器、有 iter() 的容器、生成器
                    const nd = base.named().!;
                    named_ready(b.x.c.w, base);
                    if (nd.methods.contains("next") or nd.methods.contains("iter")) return iter_for(b, n, f, e, outer);
                }
                if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array) {
                    e = mk_at(b, t.data.pointer.elem, e.span, .{ .deref = e });
                    t = t.data.pointer.elem;
                }
                if (t.data != .slice and t.data != .array) {
                    if (!is_err(t)) rep(b, "S002", op.span, $"for needs a slice, an array or a range, found {tname(b, t)}");
                    broken = true;
                } else {
                    if (!is_place(e)) { // 值（函数的结果）先存进隐藏变量，只算一次
                        const tmp = hidden_local(b, "__seq", t, op.span);
                        outer.stmts.push(b.al(), var_stmt(b, op.span, tmp, e));
                        e = local_ref(b, tmp, op.span);
                    }
                    s.seq = e;
                }
            },
        }
        srcs.push(s);
    }
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs, n.span);
    const single_range = srcs.items.len == 1 and srcs.items[0].seq == null and srcs.items[0].hi != null;
    var counter: *hir.Local = undefined;
    if (single_range) {
        const s = srcs.items[0];
        const ct = if (s.lo.!.ty.is_int()) s.lo.!.ty else tt.usize_t();
        counter = hidden_local(b, "__i", ct, n.span);
        counter.is_mut = true;
        outer.stmts.push(b.al(), var_stmt(b, n.span, counter, s.lo));
        const hi = hidden_local(b, "__hi", ct, n.span);
        outer.stmts.push(b.al(), var_stmt(b, n.span, hi, s.hi));
        const one = mk(b, ct, n.span, .{ .int = 1 });
        const step = st(b, n.span, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, counter, n.span), .rhs = one } });
        // 开左端只在 lo < hi 时前进一步。这样即使 lo 已是最大值也不会回绕。
        const guard = new_block(b, n.span);
        if (s.open_left) guard.stmts.push(b.al(), step);
        if (s.inclusive) {
            // [lo..hi]：先看 lo <= hi，体走完再看是不是到了 hi（hi 是最大值时也不回绕）
            const at_end = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .eq, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
            const cont = new_block(b, n.span);
            cont.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = at_end, .then = st(b, n.span, .{ .break_ = .{ .target = loop } }), .otherwise = null } }));
            cont.stmts.push(b.al(), step);
            loop.cont = st(b, n.span, .{ .block = cont });
        } else {
            loop.cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
            loop.cont = step;
        }
        const run = st(b, n.span, .{ .while_ = loop });
        if (s.inclusive or s.open_left) {
            guard.stmts.push(b.al(), run);
            const cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = if (s.open_left) .lt else .le, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, hi, n.span) } });
            outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond, .then = st(b, n.span, .{ .block = guard }), .otherwise = null } }));
        } else outer.stmts.push(b.al(), run);
    } else {
        // 长度：每个有长度的（切片、数组、封顶的区间），第一个当循环的长度，别的在循环前查和它一样长
        var lens = List(*hir.Expr).init(b.al());
        defer lens.deinit();
        for s in srcs.items {
            if (s.seq) |seq| {
                lens.push(mk_at(b, tt.usize_t(), seq.span, .{ .len = seq }));
            } else if (s.hi) |hi| {
                const lo = s.lo.!;
                if (lo.ty != tt.usize_t() and !is_err(lo.ty)) {
                    b.x.c.err("S002", lo.span, fmt.alloc_print(b.al(), $"a range beside other sequences counts in usize, found {tname(b, lo.ty)}"));
                    continue;
                }
                lens.push(mk_at(b, tt.usize_t(), hi.span, .{ .binary = .{ .op = .sub, .lhs = hi, .rhs = lo } }));
            }
        }
        if (lens.items.len == 0) {
            if (!broken) rep(b, "S002", n.span, $"an unbounded range (lo..) needs a slice or array beside it for the length");
            shadow_loop(b, f.body, f.captures); // LSP：序列不对（占位的类型）也试查体，里面的名字要着色、能跳
            return null;
        }
        for *s in srcs.items {
            if (s.seq == null and s.lo != null) s.lo = coerce(b, s.lo.!, tt.usize_t());
        }
        counter = hidden_local(b, "__i", tt.usize_t(), n.span);
        counter.is_mut = true;
        const len_local = hidden_local(b, "__n", tt.usize_t(), n.span);
        outer.stmts.push(b.al(), var_stmt(b, n.span, len_local, lens.items[0]));
        for other in lens.items[1..] {
            outer.stmts.push(b.al(), st(b, n.span, .{ .same_len = .{ .a = local_ref(b, len_local, n.span), .b = other } }));
        }
        outer.stmts.push(b.al(), var_stmt(b, n.span, counter, usize_const(b, 0, n.span)));
        loop.cond = mk(b, tt.bool_t, n.span, .{ .compare = .{ .op = .lt, .lhs = local_ref(b, counter, n.span), .rhs = local_ref(b, len_local, n.span) } });
        loop.cont = st(b, n.span, .{ .compound_assign = .{ .op = .add_wrap, .lhs = local_ref(b, counter, n.span), .rhs = usize_const(b, 1, n.span) } });
        outer.stmts.push(b.al(), st(b, n.span, .{ .while_ = loop }));
    }
    // 体：先绑上捕获
    const body = new_block(b, f.body.span);
    b.push_scope();
    for *c, k in f.captures, [0..) {
        if (k >= srcs.items.len) break;
        const s = srcs.items[k];
        const idx = local_ref(b, counter, c.span);
        var v: ?*hir.Expr = null;
        if (s.seq) |seq| {
            const elem = if (seq.ty.data == .slice) seq.ty.data.slice.elem else seq.ty.data.array.elem;
            var x = mk(b, elem, c.span, .{ .index = .{ .base = seq, .index = idx, .checked = false } });
            if (c.by_ref and !c.destructure) x = addr_of(b, x, c.span);
            v = x;
        } else if (s.lo != null) {
            if (c.by_ref) rep(b, "S016", c.span, $"a range element has no address");
            v = if (single_range) idx else mk(b, tt.usize_t(), c.span, .{ .binary = .{ .op = .add_wrap, .lhs = s.lo.!, .rhs = idx } });
        }
        bind_capture(b, c, v, body);
    }
    b.loops.push(b.al(), .{ .label = f.label, .w = loop });
    const inner = branch(b, f.body);
    _ = b.loops.pop();
    body.stmts.push(b.al(), inner);
    b.pop_scope();
    loop.body = st(b, f.body.span, .{ .block = body });
    return st(b, n.span, .{ .block = outer });
}

// for x in it body：迭代器（有 next(self: *Self) ?T 的）、有 iter() 给出迭代器的容器、生成器 co.Gen(T)，拆成
//   { var __it = it; while (true) { const __next = __it.next(); if (__next == null) break; const x = __next.!; body } }
// 临时的迭代器（count(10)、xs.iter()）归这个循环：有 deinit 的在循环结束时调（生成器的帧放掉）；
// 变量里的经它的地址走，不动它的主人。只有一个操作数；捕获按值（迭代器给的是值）
fn iter_for(b: *Body, n: *ast.Node, f: *ast.For, src0: *hir.Expr, outer: *hir.Block) ?*hir.Stmt {
    const s = n.span;
    const tt = b.tt();
    var src = src0;
    var base = src.ty;
    if (base.data == .pointer and !base.data.pointer.many) base = base.data.pointer.elem;
    const done = st(b, s, .{ .block = outer });
    if (!base.named().!.methods.contains("next")) {
        if (!is_place(src) and src.ty.data != .pointer) src = hoist(b, src, outer, "__src");
        const found_src = method_call(b, src, "iter", &.{}, s);
        if (found_src == null) {
            shadow_loop(b, f.body, f.captures);
            return done;
        }
        src = found_src;
    }
    var owns_iterator = false;
    var recv = src; // 调 next 的接收者
    if (src.ty.data != .pointer) {
        if (is_place(src) and is_mutable(src)) {
            recv = addr_of(b, src, s); // 变量里的：经地址
        } else {
            const it = hidden_local(b, "__it", src.ty, s);
            it.is_mut = true;
            outer.stmts.push(b.al(), var_stmt(b, s, it, src));
            recv = local_ref(b, it, s);
            const itn = src.ty.named();
            if (itn != null and itn.methods.contains("deinit")) { // 归这个循环：结束时放掉
                if (method_call(b, local_ref(b, it, s), "deinit", &.{}, s)) |d| {
                    owns_iterator = true;
                    if (src.data == .local) src.data.local.released = true;
                    outer.stmts.push(b.al(), st(b, s, .{ .scope_exit = .{ .action = st(b, s, .{ .expr = d }) } }));
                }
            }
        }
    }
    const nx = method_call(b, recv, "next", &.{}, s);
    if (nx == null) {
        shadow_loop(b, f.body, f.captures);
        return done;
    }
    if (nx.ty.data != .optional) {
        if (!is_err(nx.ty)) rep(b, "S002", s, $"'next' gives {tname(b, nx.ty)}; a for loop needs an iterator whose next() gives ?T");
        shadow_loop(b, f.body, f.captures);
        return done;
    }
    const loop = new_while(b);
    loop_attrs(b, loop, f.attrs, n.span);
    const body = new_block(b, f.body.span);
    const next = hidden_local(b, "__next", nx.ty, s);
    body.stmts.push(b.al(), var_stmt(b, s, next, nx));
    const has = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, next, s) });
    const stop = st(b, s, .{ .break_ = .{ .target = loop } });
    body.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = mk(b, tt.bool_t, s, .{ .unary = .{ .op = .not, .operand = has } }), .then = stop, .otherwise = null } }));
    b.push_scope();
    if (f.captures.len > 1) rep(b, "S010", s, $"a for over an iterator has one capture: '|x|'");
    if (f.captures.len != 0) {
        const c = &f.captures[0];
        if (c.by_ref) rep(b, "S016", c.span, $"an iterator gives values; '|*x|' needs a slice or an array");
        bind_capture(b, c, mk(b, nx.ty.data.optional, c.span, .{ .opt_value = .{ .opt = local_ref(b, next, s), .checked = false } }), body);
    }
    b.loops.push(b.al(), .{ .label = f.label, .w = loop, .owns_iterator });
    const inner = branch(b, f.body);
    _ = b.loops.pop();
    body.stmts.push(b.al(), inner);
    b.pop_scope();
    loop.body = st(b, f.body.span, .{ .block = body });
    outer.stmts.push(b.al(), st(b, s, .{ .while_ = loop }));
    return done;
}

// 循环的属性（llvm.md 第 5 节）：@unroll / @unroll(n)、@vectorize(…)、@float_mode(.fast / .strict)
pub fn loop_attrs(b: *Body, w: *hir.While, attrs: []ast.Attr, at: ast.Span) void {
    for a in attrs {
        if (a.name == "float_mode") {
            const el: []const u8 = if (a.args.len == 1 and a.args[0].data == .enum_lit) a.args[0].data.enum_lit else "";
            if (el == "fast" or el == "strict") {
                w.float_mode = if (el == "fast") 1 else 2;
            } else {
                rep(b, "S025", a.span, $"'@float_mode' takes .fast or .strict");
            }
            continue;
        }
        if (a.name != "unroll" and a.name != "vectorize") {
            other_attr(b.x.c, a, "a loop");
            continue;
        }
        const unroll = a.name == "unroll";
        const usage = if (unroll) "'@unroll' takes nothing (unroll fully) or a count (1 means don't unroll)" else "'@vectorize' takes nothing, true / false, a vector width, .independent or .require";
        if (a.args.len == 0) {
            if (unroll) w.unroll = -1 else w.vectorize = 1;
            continue;
        }
        const arg = a.args[0];
        if (!unroll and a.args.len == 1 and arg.data == .enum_lit) {
            if (arg.data.enum_lit == "independent") {
                w.vectorize = 1;
                w.independent = true;
            } else if (arg.data.enum_lit == "require") { // 一定要向量化：release 档没做成是错误 S032（生成那一步查）
                w.vectorize = 1;
                const req = b.at(at);
                var have = false;
                for x in b.x.c.w.vectorize_required.items {
                    if (x.unit == req.unit and x.begin == req.begin) have = true; // 泛型实例、贴进来的同一处只记一次
                }
                if (!have) b.x.c.w.vectorize_required.push(b.x.c.w.a, req);
            } else {
                rep(b, "S025", a.span, $"{usage}");
            }
            continue;
        }
        if (!unroll and arg.data == .bool_lit) {
            w.vectorize = if (arg.data.bool_lit) 1 else 0;
            continue;
        }
        const v = const_int(ct_known(check(b, arg, b.tt().int_t(32, false, false))));
        if (a.args.len != 1 or v == null or v == 0 or v > 1024) {
            rep(b, "S025", a.span, $"{usage}");
            continue;
        }
        if (unroll) {
            w.unroll = v as i32;
        } else {
            w.vectorize = 1;
            w.vector_width = v as u32;
        }
    }
}
