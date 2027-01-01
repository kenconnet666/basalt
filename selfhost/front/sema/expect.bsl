// 测试断言：#expect（失败时把表达式的各部分的值打出来：power assert）、#expect_snapshot、#expect_error（从 builtins.bsl 拆出来）

import std.core.mem;
import std.core.collections.{RawList};
import std.core.seq;
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok};
import .checker.{Span};
import .hir;
import .types;

// #expect 失败时返回 error.expect_failed，调用方显式处理。
fn expect_type(b: *Body) *Type {
    const tt = b.tt();
    b.x.c.w.note_error("expect_failed");
    return tt.error_union(tt.void_t);
}

// #expect 的条件里 and 串着的一段：它要先算的语句（pre）、没过时要写出来的值。一段在前面几段都成立以后才算
const Clause = struct { node: *ast.Node, pre: *hir.Block, parts: RawList(Part) = .{} };

// #expect 正查的条件：按内容比的（可空、结构体、元组、数组、重载的 ==）在比较展开以前把两边存进隐藏变量、记到那一段里，
// 失败时打出来。认位置：里面套着的比较（lambda 里的、实参里的）不算
pub const Watch = struct { clauses: []Clause };

/// 查 at 处的比较时，按内容比的一边 e：#expect 盯着的就存起来，给存着的那个
pub fn watched(b: *Body, at: ast.Span, e: *hir.Expr, side: []const u8) *hir.Expr {
    const w = b.watch ?? return e;
    if (is_err(e.ty) or e.ty.is_untyped() or e.ty.data == .noreturn) return e;
    for *k in w.clauses {
        if (k.node.span.begin == at.begin and k.node.span.end == at.end)
            return noted(b, side, hoist_parts(b, e, k.pre, &k.parts), k.pre, &k.parts);
    }
    return e;
}

// e 存进隐藏变量，失败时写成 “text = 值”
fn noted(b: *Body, text: []const u8, e: *hir.Expr, pre: *hir.Block, parts: *RawList(Part)) *hir.Expr {
    const local = hoist_side(b, e, pre);
    parts.push(b.al(), .{ .text, .value = local });
    return local;
}

// #expect(cond)：cond 是一个比较时两边各算一次、存进隐藏变量，失败时打出两边的值。a and b and c 一段段算，没过的写是哪一段、那一段里的值
pub fn expect_test(b: *Body, n: *ast.Node, arg: *ast.Node) *hir.Expr {
    const s = n.span;
    const rt = expect_type(b);
    // power assert：条件里能打出来的子表达式按算的先后存进隐藏变量，失败时一个个打出值（运行器的 expect_note；只在测试构建里有）
    const notes = has_runner(b, "expect_note");
    var clauses: RawList(Clause) = .{};
    defer {
        for *k in clauses.items { k.parts.deinit(b.al()); }
        clauses.deinit(b.al());
    }
    // a or b or c 也一段段算：没过就是每一段都不成立，都写出来
    const any = notes and arg.data == .binary and arg.data.binary.op == .kw_or;
    clauses_of(b, arg, if (any) .kw_or else .kw_and, &clauses);
    var watch = Watch{ .clauses = clauses.items };
    const outer = b.watch;
    b.watch = if (notes) &watch else null;
    const c = expr(b, arg, b.tt().bool_t);
    b.watch = outer;
    if (is_err(c.ty)) return error_expr(b, s);
    b.prove(c);
    // x is .v c and c == …：外面套着一层名字的声明（arithmetic.bsl 的 named_chain）。拆里面的那串，声明放在最前面
    var names: ?*hir.Block = null;
    var chain = c;
    if (!any and clauses.items.len > 1 and names_in(arg)) if (c.data is .stmt_expr x) if (x.value) |v| {
        names = x.body;
        chain = v;
    };
    var conds: RawList(*hir.Expr) = .{};
    defer conds.deinit(b.al());
    if (notes and clauses.items.len > 1 and split(b, arg, if (any) .kw_or else .kw_and, chain, &conds))
        return if (any) any_clause(b, s, rt, arg, clauses.items, conds.items)
            else each_clause(b, s, rt, arg, clauses.items, conds.items, names);
    // 一段：两边不一样时标题里就写左右
    const k = &clauses.items[0];
    if (clauses.items.len > 1) k.* = .{ .node = arg, .pre = new_block(b, s) }; // 编译期就知道的
    const pre = k.pre;
    const x = mem.create(b.al(), hir.Expect);
    x.* = .{ .ok = c, .text = n_text(b, arg.span) };
    if (k.parts.items.len != 0 or (notes and c.data == .compare and by_name(b, &c.data.compare, pre, &k.parts))) {
        // 按内容比的（watched）、比标签的：两边已经存好了
    } else if (c.data == .compare and types.expect_kind(c.data.compare.lhs.ty) != .plain) {
        const cmp = &c.data.compare;
        x.kind = types.expect_kind(cmp.lhs.ty);
        // 左边整个算完（存进隐藏变量）再碰右边：右边可能看左边改过的状态（reader.read(37) == text[37..reader.end()]）
        if (notes) cmp.lhs = hoist_parts(b, cmp.lhs, pre, &k.parts);
        cmp.lhs = hoist_side(b, cmp.lhs, pre);
        if (notes) cmp.rhs = hoist_parts(b, cmp.rhs, pre, &k.parts);
        cmp.rhs = hoist_side(b, cmp.rhs, pre);
        x.lhs = cmp.lhs;
        x.rhs = cmp.rhs;
        x.op = cmp.op;
    } else if (notes) {
        x.ok = hoist_parts(b, c, pre, &k.parts);
    }
    if (k.parts.items.len == 0) return stmt_expr(b, rt, s, pre, mk(b, rt, s, .{ .expect = x }));
    // const r = 断言（没过的打出标题）; if (!ok) { expect_note("price * qty", t1); … } r
    x.ok = hoist_side(b, x.ok, pre);
    const r = hoist_side(b, mk(b, rt, s, .{ .expect = x }), pre);
    const told = new_block(b, s);
    for pt in k.parts.items { note(b, s, told, pt); }
    unless(b, s, pre, x.ok, told, null);
    return stmt_expr(b, rt, s, pre, r);
}

// op（and、or）串着的每一段，从左往右
fn clauses_of(b: *Body, n: *ast.Node, op: Tok, out: *RawList(Clause)) void {
    if (n.data is .binary x) {
        if (x.op == op) {
            clauses_of(b, x.lhs, op, out);
            clauses_of(b, x.rhs, op, out);
            return;
        }
    }
    out.push(b.al(), .{ .node = n, .pre = new_block(b, n.span) });
}

// 查好的条件照同样的样子拆开，和 clauses_of 一段对一段。编译期就定了结果的（右边没查）对不上：false
fn split(b: *Body, n: *ast.Node, op: Tok, e: *hir.Expr, out: *RawList(*hir.Expr)) bool {
    if (n.data is .binary x) {
        if (x.op == op) {
            if (e.data is .logical l) {
                return l.is_and == (op == .kw_and)
                    and split(b, x.lhs, op, l.lhs, out) and split(b, x.rhs, op, l.rhs, out);
            }
            return false;
        }
    }
    out.push(b.al(), e);
    return true;
}

// { 第一段要先算的; const ok = 第一段; if (!ok) { r = 断言; 写第一段里的值 } else { 第二段…… } } r
// names：条件里 is 取的名字在哪声明
fn each_clause(
    b: *Body, s: ast.Span, rt: *Type, arg: *ast.Node, clauses: []Clause, conds: []const *hir.Expr, names: ?*hir.Block
) *hir.Expr {
    const result = hidden_local(b, "__expect", rt, s);
    var rest: ?*hir.Block = null; // 从最后一段往前接
    var i = clauses.len;
    while (i > 0) {
        i -= 1;
        const k = &clauses[i];
        const at = k.node.span;
        var c = conds[i];
        if (asked(c)) |x|
            k.parts.push(b.al(), .{ .text = n_text(b, k.node.data.is_bind.is.data.binary.lhs.span), .value = x })
        else if (k.parts.items.len == 0 and !(c.data == .compare and by_name(b, &c.data.compare, k.pre, &k.parts)))
            c = hoist_parts(b, c, k.pre, &k.parts);
        const ok = hoist_side(b, c, k.pre);
        const x = mem.create(b.al(), hir.Expect);
        x.* = .{ .ok, .text = n_text(b, arg.span) };
        const judge = st(b, s, .{ .assign = .{
            .lhs = local_ref(b, result, s),
            .rhs = mk(b, rt, s, .{ .expect = x })
        } });
        const told = new_block(b, s);
        if (rest == null) k.pre.stmts.push(b.al(), judge) else told.stmts.push(b.al(), judge);
        note(b, s, told, .{ .text = n_text(b, at), .value = ok });
        for pt in k.parts.items { note(b, s, told, pt); }
        unless(b, s, k.pre, ok, told, rest);
        rest = k.pre;
    }
    const all = new_block(b, s);
    if (names) |x| all.stmts.append_slice(b.al(), x.stmts.items);
    all.stmts.push(b.al(), var_stmt(b, s, result, null));
    all.stmts.push(b.al(), st(b, s, .{ .block = rest.! }));
    return stmt_expr(b, rt, s, all, local_ref(b, result, s));
}

// x is .v c 这一段问的是谁（它先存进了隐藏变量）：没过时写出它是什么；别的段是 null
fn asked(c: *const hir.Expr) ?*hir.Expr {
    const test = if (c.data is .logical l and l.rhs.data is .stmt_expr) l.lhs else return null;
    var t = if (test.data is .stmt_expr x) x.value ?? return null else return null;
    if (t.data is .logical l) t = l.lhs; // ?U：先有没有值
    return switch (t.data) {
        .opt_has => |x| x,
        .compare => |x| switch (x.lhs.data) { .tag_of, .opt_has => |y| y, else => null },
        else => null
    };
}

// { 第一段要先算的; const ok = 第一段; if (!ok) { 第二段…… 最后一段：r = 断言; if (!ok) { 写每一段里的值 } } else r = 断言（过了） } r
fn any_clause(
    b: *Body, s: ast.Span, rt: *Type, arg: *ast.Node, clauses: []Clause, conds: []const *hir.Expr
) *hir.Expr {
    const result = hidden_local(b, "__expect", rt, s);
    const oks = mem.alloc(b.al(), *hir.Expr, clauses.len);
    for *k, c0, i in clauses, conds, [0..) {
        var c = c0;
        if (k.parts.items.len == 0 and !(c.data == .compare and by_name(b, &c.data.compare, k.pre, &k.parts)))
            c = hoist_parts(b, c, k.pre, &k.parts);
        oks[i] = hoist_side(b, c, k.pre);
    }
    const judge: Fn(*hir.Expr) *hir.Stmt = |ok| => {
        const x = mem.create(b.al(), hir.Expect);
        x.* = .{ .ok, .text = n_text(b, arg.span) };
        return st(b, s, .{ .assign = .{ .lhs = local_ref(b, result, s), .rhs = mk(b, rt, s, .{ .expect = x }) } });
    };
    var rest: ?*hir.Block = null; // 从最后一段往前接
    var i = clauses.len;
    while (i > 0) {
        i -= 1;
        const k = &clauses[i];
        if (rest) |x| {
            const passed = new_block(b, s);
            passed.stmts.push(b.al(), judge(oks[i]));
            unless(b, s, k.pre, oks[i], x, passed);
        } else {
            k.pre.stmts.push(b.al(), judge(oks[i]));
            const told = new_block(b, s);
            for *each, n in clauses, [0..) {
                for pt in each.parts.items { // 前面几段写过的不再写
                    const said = pt.pure
                        and seq.items(clauses[0..n]).any(|c| => seq.items(c.parts.items).any(|p| => p.text == pt.text));
                    if (!said) note(b, s, told, pt);
                }
            }
            unless(b, s, k.pre, oks[i], told, null);
        }
        rest = k.pre;
    }
    const all = new_block(b, s);
    all.stmts.push(b.al(), var_stmt(b, s, result, null));
    all.stmts.push(b.al(), st(b, s, .{ .block = rest.! }));
    return stmt_expr(b, rt, s, all, local_ref(b, result, s));
}

// expect_note("text", value)
fn note(b: *Body, s: ast.Span, to: *hir.Block, pt: Part) void {
    const text = mk(b, b.tt().slice(b.tt().u8_t(), true), s, .{ .str = pt.text });
    const call = call_std(b, "std.diag.runner", "expect_note", &.{}, &.{ text, pt.value }, b.at(s));
    to.stmts.push(b.al(), st(b, s, .{ .expr = call }));
}

// if (!ok) then else otherwise。没有位置：没过的那一边不算没走过的分支（覆盖率按条件的位置记）
fn unless(b: *Body, s: ast.Span, to: *hir.Block, ok: *hir.Expr, then: *hir.Block, otherwise: ?*hir.Block) void {
    const failed = mk_at(b, b.tt().bool_t, Span{}, .{ .unary = .{ .op = .not, .operand = ok } });
    to.stmts.push(b.al(), st(b, s, .{ .if_ = .{
        .cond = failed,
        .then = st(b, s, .{ .block = then }),
        .otherwise = if (otherwise) |x| st(b, s, .{ .block = x }) else null
    } }));
}

const Part = struct { text: []const u8, value: *hir.Expr, pure: bool = false }; // pure：再算一遍也一样

// 比的是标签、有没有值、枚举：打出来的该是那个值（.red、null），不是编号和 true / false
fn by_name(b: *Body, cmp: *hir.Compare, pre: *hir.Block, parts: *RawList(Part)) bool {
    switch (cmp.lhs.data) {
        .opt_has => |*o| { // x == null
            o.* = noted(b, n_text(b, n_span(b, o.*)), hoist_parts(b, o.*, pre, parts), pre, parts);
            return true;
        },
        .tag_of => |*u| { // s == .none、s is .rect
            if (is_constant(cmp.rhs)) {
                u.* = noted(b, n_text(b, n_span(b, u.*)), hoist_parts(b, u.*, pre, parts), pre, parts);
                return true;
            }
        },
        else => {},
    }
    if (cmp.lhs.ty.data != .enum_) return false;
    cmp.lhs = noted(b, "left", hoist_parts(b, cmp.lhs, pre, parts), pre, parts);
    cmp.rhs = noted(b, "right", hoist_parts(b, cmp.rhs, pre, parts), pre, parts);
    return true;
}

// 在 #expect 的说明里打出来有用的值：标量、文字，和它们的切片、数组、可空的（xs.eql(ys) 的两边）
fn printable(t: *Type) bool {
    switch (t.data) {
        .slice => |s| return printable(s.elem),
        .array => |x| return printable(x.elem),
        .optional => |x| return printable(x),
        else => {},
    }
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
    // 同一个东西写过了（sum(x, x)；传进去时转了类型的）：没有副作用的不再写一遍
    const same = pure(inner);
    if (same and seq.items(parts.items).any(|p| => p.text == text)) return inner;
    const local = hoist_side(b, inner, pre);
    parts.push(b.al(), .{ .text, .value = local, .pure = same });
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
    if (!has_runner(b, "expect_snapshot")) {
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

// 有测试的运行器、里面有 name。没有系统的目标上不算：那里的运行器是 std/wasm/testing.bsl 自己的，diag 的这个就算读进来了
// （同一个文件夹里的 fuzz.bsl 有人要）也不能用——它带着整套要系统的运行时
fn has_runner(b: *Body, name: []const u8) bool {
    return !b.x.c.w.prog.target.is_bare() and std_decl(b.x.c.w, "std.diag.runner", name) != null;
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
    const outer = mem.replace(&b.fails_anyway, true);
    const e = check(b, args[1], null);
    b.fails_anyway = outer;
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
