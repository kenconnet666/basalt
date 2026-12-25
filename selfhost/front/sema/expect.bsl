// 测试断言：#expect（失败时把表达式的各部分的值打出来：power assert）、#expect_snapshot、#expect_error（从 builtins.bsl 拆出来）

import std.core.mem;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .checker.{Span};
import .hir;
import .types;

// #expect 失败时返回 error.expect_failed，调用方显式处理。
fn expect_type(b: *Body) *Type {
    const tt = b.tt();
    b.x.c.w.note_error("expect_failed");
    return tt.error_union(tt.void_t);
}

// #expect(cond)：cond 是一个比较时两边各算一次、存进隐藏变量，失败时打出两边的值
pub fn expect_test(b: *Body, n: *ast.Node, arg: *ast.Node) *hir.Expr {
    const s = n.span;
    const rt = expect_type(b);
    var c = expr(b, arg, b.tt().bool_t);
    if (is_err(c.ty)) return error_expr(b, s);
    const pre = new_block(b, s);
    const x = mem.create(b.al(), hir.Expect);
    x.* = .{ .ok = c, .text = n_text(b, arg.span) };
    // power assert：条件里能打出来的子表达式按算的先后存进隐藏变量，失败时一个个打出值（运行器的 expect_note；只在测试构建里有）
    var parts: RawList(Part) = .{};
    defer parts.deinit(b.al());
    const notes = std_decl(b.x.c.w, "std.diag.runner", "expect_note") != null;
    if (c.data == .compare and types.expect_kind(c.data.compare.lhs.ty) != .plain) {
        const cmp = &c.data.compare;
        x.kind = types.expect_kind(cmp.lhs.ty);
        // 左边整个算完（存进隐藏变量）再碰右边：右边可能看左边改过的状态（reader.read(37) == text[37..reader.end()]）
        if (notes) cmp.lhs = hoist_parts(b, cmp.lhs, pre, &parts);
        cmp.lhs = hoist_side(b, cmp.lhs, pre);
        if (notes) cmp.rhs = hoist_parts(b, cmp.rhs, pre, &parts);
        cmp.rhs = hoist_side(b, cmp.rhs, pre);
        x.lhs = cmp.lhs;
        x.rhs = cmp.rhs;
        x.op = cmp.op;
    } else if (notes) {
        c = hoist_parts(b, c, pre, &parts);
    }
    x.ok = c;
    if (parts.items.len > 0) { // if (!ok) { expect_note("price * qty", t1); … }
        const ok = hoist_side(b, c, pre);
        x.ok = ok;
        const notes_blk = new_block(b, s);
        for pt in parts.items {
            const text = mk(b, b.tt().slice(b.tt().u8_t(), true), s, .{ .str = pt.text });
            notes_blk.stmts.push(
                b.al(),
                st(b, s, .{ .expr = call_std(
                    b,
                    "std.diag.runner",
                    "expect_note",
                    &.{},
                    &.{ text, pt.value },
                    b.at(s)
                ) })
            );
        }
        // 没有位置：测试以外的 #expect，没过的那一边也不算没走过的分支（覆盖率按条件的位置记）
        const failed = mk_at(b, b.tt().bool_t, Span{}, .{ .unary = .{ .op = .not, .operand = ok } });
        pre.stmts.push(
            b.al(),
            st(b, s, .{ .if_ = .{ .cond = failed, .then = st(b, s, .{ .block = notes_blk }), .otherwise = null } })
        );
    }
    return stmt_expr(b, rt, s, pre, mk(b, rt, s, .{ .expect = x }));
}

const Part = struct { text: []const u8, value: *hir.Expr };

// 能在 #expect 的说明里打出来的值（插值认得的标量）
fn printable(t: *Type) bool {
    return t.is_int()
        or t.is_float()
        or t.is_decimal()
        or t.is_fixed()
        or t.data == .bool_
        or t.data == .enum_
        or t.data == .error_set
        or types.is_string(t);
}

// e 的子表达式（先下面的、从左往右，同算的先后）里能打出来的、不是常量的，存进隐藏变量、记进 parts；返回换好的 e。
// 先后不能变：兄弟里前面的一个留在原处、又不是纯的（里面有调用）时，后面的都不提前（不然它们先算了）；
// and / or 的右边不动（只在左边成立 / 不成立时才算，提前存会改掉短路）；e 本身不记（调用方处理）
fn hoist_parts(b: *Body, e: *hir.Expr, pre: *hir.Block, parts: *RawList(Part)) *hir.Expr {
    var blocked = false;
    switch (e.data) {
        .binary => |*x| {
            x.lhs = hoist_next(b, x.lhs, pre, parts, &blocked);
            x.rhs = hoist_next(b, x.rhs, pre, parts, &blocked);
        },
        .compare => |*x| {
            x.lhs = hoist_next(b, x.lhs, pre, parts, &blocked);
            x.rhs = hoist_next(b, x.rhs, pre, parts, &blocked);
        },
        .unary => |*x| x.operand = hoist_next(b, x.operand, pre, parts, &blocked),
        .cast => |*x| x.value = hoist_next(b, x.value, pre, parts, &blocked),
        .logical => |*x| x.lhs = hoist_next(b, x.lhs, pre, parts, &blocked),
        .call => |*x| {
            for *a in x.args { a.* = hoist_next(b, a.*, pre, parts, &blocked); }
        },
        else => {},
    }
    return e;
}

// 兄弟里的下一个：前面挡住了就照原样
fn hoist_next(b: *Body, e: *hir.Expr, pre: *hir.Block, parts: *RawList(Part), blocked: *bool) *hir.Expr {
    if (blocked.*) return e;
    const r = hoist_part(b, e, pre, parts);
    if (r.data != .local and !pure(r)) blocked.* = true;
    return r;
}

fn hoist_part(b: *Body, e: *hir.Expr, pre: *hir.Block, parts: *RawList(Part)) *hir.Expr {
    const inner = hoist_parts(b, e, pre, parts);
    if (!printable(inner.ty) or is_constant(inner) or parts.items.len >= 16) return inner;
    const at = n_span(b, inner);
    const text = n_text(b, at);
    const local = hoist_side(b, inner, pre);
    parts.push(b.al(), .{ .text, .value = local });
    return local;
}

// 算它没有副作用、也不看会被改的状态以外的东西（里面没有调用）：后算先算一样、算两遍和算一遍一样（#expect 的子表达式、xs[^1] 的长度）
pub fn pure(e: *const hir.Expr) bool {
    return switch (e.data) {
        .int, .float, .float_bits, .rat, .bool_, .str, .local, .global, .type_value, .opt_none, .error_const, .fn_ref => true,
        .binary => |x| pure(x.lhs) and pure(x.rhs),
        .compare => |x| pure(x.lhs) and pure(x.rhs),
        .unary => |x| pure(x.operand),
        .cast => |x| pure(x.value),
        .field => |x| pure(x.base),
        .deref => |x| pure(x),
        else => false,
    };
}

fn hoist_side(b: *Body, side: *hir.Expr, pre: *hir.Block) *hir.Expr {
    const at = n_span(b, side);
    const l = hidden_local(b, "__expect", side.ty, at);
    pre.stmts.push(b.al(), var_stmt(b, at, l, side));
    return local_ref(b, l, at);
}

// #expect_snapshot(v)：v 写成文字和存着的快照比（运行器的 expect_snapshot；只在测试构建里有）
pub fn expect_snapshot(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (std_decl(b.x.c.w, "std.diag.runner", "expect_snapshot") == null) {
        b.x.c.err("S004", b.at(s), "#expect_snapshot only works in tests (basalt test)");
        return error_expr(b, s);
    }
    var v = check(b, args[0], null);
    if (is_err(v.ty)) return error_expr(b, s);
    if (v.ty.data == .untyped_int) v = coerce(b, v, tt.int_t(64, true, false));
    if (v.ty.data == .untyped_float) v = coerce(b, v, tt.f64_t());
    const u = b.x.c.src();
    var line: u32 = 1;
    for ch in u.text[0..#min(s.begin as usize, u.text.len)] {
        if (ch == '\n') line += 1;
    }
    const str = tt.slice(tt.u8_t(), true);
    const key = mk(b, str, s, .{ .str = u.key });
    const shown = mk(b, str, s, .{ .str = u.path });
    const ln = mk(b, tt.int_t(32, false, false), s, .{ .int = line as i512 });
    return call_std(b, "std.diag.runner", "expect_snapshot", &.{}, &.{ key, shown, ln, v }, b.at(s));
}

// #expect_error(error.x, e)：e 要是错误 x（没出错、是别的错误都算失败，打出拿到的）
pub fn expect_error(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len != 2) {
        rep(b, "S010", s, $"#expect_error takes the expected error and an error union: '#expect_error(error.x, f())'");
        return error_expr(b, s);
    }
    const rt = expect_type(b);
    const e = check(b, args[1], null);
    if (args[0].data != .error_lit) {
        rep(b, "S002", args[0].span, $"the first argument of #expect_error is the expected error: 'error.x'");
        return error_expr(b, s);
    }
    const want = args[0].data.error_lit;
    if (b.x.c.w.opts.index != null) _ = check(b, args[0], tt.any_error()); // LSP：error.x 照普通的写法登记（着色、悬停）
    if (e.ty.data != .error_union) {
        if (!is_err(e.ty)) rep(b, "S002", args[1].span, $"#expect_error needs an error union, found {tname(b, e.ty)}");
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const tmp = hidden_local(b, "__res", e.ty, args[1].span);
    pre.stmts.push(b.al(), var_stmt(b, args[1].span, tmp, e));
    const got = mk(b, tt.any_error(), args[1].span, .{ .err_code = local_ref(b, tmp, args[1].span) }); // 没出错是 0
    b.x.c.w.note_error(want);
    const w = mk(b, tt.any_error(), args[0].span, .{ .error_const = want });
    const x = mem.create(b.al(), hir.Expect);
    x.* = .{
        .ok = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .eq, .lhs = got, .rhs = w } }),
        .kind = .error_union,
        .lhs = got,
        .rhs = w,
        .text = n_text(b, args[0].span.to(args[1].span))
    };
    return stmt_expr(b, rt, s, pre, mk(b, rt, s, .{ .expect = x }));
}
