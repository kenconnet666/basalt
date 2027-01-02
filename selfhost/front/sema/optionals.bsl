//*
可选值和错误的表达式（syntax.md 第 9、10 节）：?T 的包装和解开（.?、??、if 的捕获）、错误联合（try、catch、orelse 这些），
编译器加的只存一次的局部变量。从 exprs.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import .lent;
import .code_index.{index_builtin, probing, probe_errors};
import std.core.mem;
import std.core.fmt;
import std.core.seq;
import std.core.collections.{List};
import basalt.syntax.ast;
import .hir;
import .stale;
import .ops;
import .types;

// 编译器自己加的局部变量（存一次的值）：不进作用域、不进调试信息
pub fn hidden_local(b: *Body, name: []const u8, ty: *Type, span: ast.Span) *hir.Local {
    const l = mem.create(b.al(), hir.Local);
    l.* = .{ .name, .ty, .span = b.at(span), .hidden = true, .depth = b.depth };
    // SQL 查询的参数（值都拷在里面）：查询值拿着它的地址，常常在里层的块里拼、外面用——
    //     if (req.query("q")) |word| { q = q.where(|e| => e.note.contains(word)); }
    // 存储提到函数这一层；循环里的每一轮用同一处，只能到循环体这一层
    if (b.in_query != 0 and (name == "__lit" or name == "__elems")) {
        l.long = true;
        l.depth = #min(l.depth, if (b.loops.items.len == 0) 1 else b.loops.items[^1].outside +| 1); // 占位的循环（LSP 看推不出类型的 lambda）没有层，记的是最大的数
    }
    return l;
}

pub fn local_ref(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    return mk(b, l.ty, span, .{ .local = l });
}

// 先跑一段语句再取值
pub fn stmt_expr(b: *Body, ty: *Type, span: ast.Span, body: *hir.Block, value: ?*hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .stmt_expr = .{ .body, .value } });
}

pub fn var_stmt(b: *Body, span: ast.Span, l: *hir.Local, init: ?*hir.Expr) *hir.Stmt {
    if (init) |e| {
        stale.holds(b, l, e, l.depth);
        if (l.points_to == null) l.points_to = escaping_local(e); // 贴进来的函数的参数、try 的临时值：经它拿到的也指着那里（S031）
        lent.put(b, l, e);
    }
    return st(b, span, .{ .var_ = .{ .local = l, .init } });
}

// 要的是可空值本身：这个名字即使判过空也不缩小
pub fn check_optional(b: *Body, n: *ast.Node) *hir.Expr {
    if (n.data != .ident and n.data != .field and n.data != .deref) return check(b, n, null); // 名字，或者一条字段路径（x.f、p.*：只管最外面那一段）
    const outer = b.keep_optional;
    b.keep_optional = true;
    const r = check(b, n, null);
    b.keep_optional = outer;
    return r;
}

// x.!：!T 取值，出错就停（所有档都查，先打错误返回追踪）；?T 取值，没有值就停
pub fn unwrap_error(b: *Body, n: *ast.Node, base: *ast.Node) *hir.Expr {
    const kept = b.addr_of_unwrap; // &x.!：去掉 .! 就成了可空值自己的地址，不算多余；只管这一层，左边里面的照常
    b.addr_of_unwrap = false;
    const a = check_optional(b, base);
    if (a.ty.data == .optional and kept) return mk(b, a.ty.data.optional, n.span, .{ .opt_value = .{ .opt = a } });
    if (a.ty.data == .optional) {
        // 判过空了：.! 多余。局部变量的，或者字段路径的（Body.narrowed_path，经过联合的变体、刚存了值的也算）。
        b.skip_quiet = true;
        defer b.skip_quiet = false;
        const known = if (a.data is .local l) b.narrowed(l, base.span) != null
            else base.data in .{ .field, .deref } and b.narrowed_path(a, base.span) != null;
        if (known) {
            const path = b.x.c.span_text(b.at(base.span));
            warn(b, "S116", n.span, $"'{path}' was already checked for null here, so '.!' isn't needed");
            fix(b, "drop the '.!'", .{ .begin = base.span.end, .end = n.span.end }, "");
        }
        return mk(b, a.ty.data.optional, n.span, .{ .opt_value = .{ .opt = a } }); // 可当左值，两档都查
    }
    if (a.ty.data != .error_union) {
        if (!is_err(a.ty)) {
            rep(b, "S002", n.span, $"'.!' needs an error union or an optional, found {tname(b, a.ty)}");
            fix(b, "drop the '.!' (this can't fail)", .{ .begin = base.span.end, .end = n.span.end }, "");
        }
        return error_expr(b, n.span);
    }
    const eu = a.ty.data.error_union;
    const tt = b.tt();
    const tmp = hidden_local(b, "__res", a.ty, base.span);
    tmp.once = true;
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, base.span, tmp, a));
    const code = mk(b, tt.any_error(), n.span, .{ .err_code = local_ref(b, tmp, base.span) });
    const name = mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .error_name = code });
    var args = List(*hir.Expr).init(b.al());
    args.push(name);
    const stop = mk(b, tt.noreturn_t, n.span, .{ .intrinsic = .{ .op = .panic_error, .args = args.to_owned_slice() } });
    const is_e = mk(b, tt.bool_t, n.span, .{ .err_is_err = local_ref(b, tmp, base.span) });
    pre.stmts.push(
        b.al(),
        st(b, n.span, .{ .if_ = .{ .cond = is_e, .then = st(b, n.span, .{ .expr = stop }), .otherwise = null } })
    );
    if (eu.payload.data == .void_) return stmt_expr(b, tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    return stmt_expr(
        b,
        eu.payload,
        n.span,
        pre,
        mk(b, eu.payload, n.span, .{ .err_value = local_ref(b, tmp, base.span) })
    );
}

fn is_fn_box(n: *const ast.Node) bool {
    return n.data == .builtin_call and n.data.builtin_call.name == "fn_box";
}

// x ?? y / x catch y 的结果类型：一般是 x 的值的类型；x 是 []T、y 是 []const T 时是 []const T，指针一样
fn peer_slice(b: *Body, payload: *Type, rhs: *hir.Expr) *Type {
    if (payload.data == .pointer and types.can_requalify(payload, rhs.ty)) return rhs.ty;
    if (payload.data != .slice or rhs.ty.data != .slice) return payload;
    const ps = payload.data.slice;
    const rs = rhs.ty.data.slice;
    if (!ps.is_const and rs.is_const and rs.elem == ps.elem)
        return b.tt().slice_z(ps.elem, true, ps.zero_end and rs.zero_end);
    return payload;
}

// 根据类型和空值身份对应标签。子集会重新编号，不能按原联合的编号读取新联合。
fn result_index(to: *Type, payload: *Type, absent: bool) ?u32 {
    for v, i in to.data.union_.variants.items, [0..) {
        if (v.payload == payload and (v.name == "null") == absent) return i as u32;
    }
    return null;
}

pub fn tag_matches(b: *Body, value: *hir.Expr, i: usize) *hir.Expr {
    const tag = value.ty.data.union_.tag.!;
    const lhs = mk_at(b, tag, value.span, .{ .tag_of = value });
    const rhs = mk_at(b, tag, value.span, .{ .int = i as i512 });
    return mk_at(b, b.tt().bool_t, value.span, .{ .compare = .{ .op = .eq, .lhs, .rhs } });
}

// value 已经存入临时变量：逐个分支重建成 to 的同一分支
fn select_result(b: *Body, value: *hir.Expr, to: *Type) ?*hir.Expr {
    var result: ?*hir.Expr = null;
    for v, i in value.ty.data.union_.variants.items, [0..) {
        const payload = if (v.payload.data == .void_) mk_at(b, v.payload, value.span, .undef)
            else mk_at(b, v.payload, value.span, .{ .payload = .{
                .base = value,
                .variant = i as u32,
                .checked = false
            } });
        if (to == v.payload and v.name != "null") return payload;
        if (to.data != .union_ or !to.data.union_.choice) return null;
        const mapped = result_index(to, v.payload, v.name == "null") ?? return null;
        const one = mk_at(b, to, value.span, .{ .union_init = .{
            .variant = mapped,
            .payload = if (v.payload.data == .void_) null else payload
        } });
        if (result) |prev| {
            result = mk_at(b, to, value.span, .{ .if_expr = .{
                .cond = tag_matches(b, value, i),
                .then = one,
                .otherwise = prev
            } });
        } else result = one;
    }
    return result;
}

// 转交一个子联合时，所有来源分支都必须在目的类型中精确存在。先求值一次，再逐项重建。
pub fn widen_choice(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const at = ast.Span{ .begin = e.span.begin, .end = e.span.end };
    const tmp = hidden_local(b, "__forward", e.ty, at);
    const result = select_result(b, local_ref(b, tmp, at), to) ?? return mismatch(b, e, to);
    const pre = new_block(b, at);
    pre.stmts.push(b.al(), var_stmt(b, at, tmp, e));
    return stmt_expr(b, to, at, pre, result);
}

// ?A 给 A | B | null：有值是 A 那一支，没有是 null 那一支
pub fn widen_optional(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const inner = e.ty.data.optional;
    const some = result_index(to, inner, false) ?? return mismatch(b, e, to);
    const none = result_index(to, b.tt().void_t, true) ?? return mismatch(b, e, to);
    const at = ast.Span{ .begin = e.span.begin, .end = e.span.end };
    const tmp = hidden_local(b, "__forward", e.ty, at);
    const pre = new_block(b, at);
    pre.stmts.push(b.al(), var_stmt(b, at, tmp, e));
    const payload = mk_at(b, inner, e.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, at), .checked = false } });
    return stmt_expr(b, to, at, pre, mk_at(b, to, e.span, .{ .if_expr = .{
        .cond = mk_at(b, b.tt().bool_t, e.span, .{ .opt_has = local_ref(b, tmp, at) }),
        .then = mk_at(b, to, e.span, .{ .union_init = .{ .variant = some, .payload } }),
        .otherwise = mk_at(b, to, e.span, .{ .union_init = .{ .variant = none, .payload = null } })
    } }));
}

const CatchParts = struct { failed: *hir.Expr, failure: *hir.Expr, success: *hir.Expr };

// ref（!T，已求值的局部值）出错了没有
pub fn failure_test(b: *Body, ref: *hir.Expr) *hir.Expr {
    return mk_at(b, b.tt().bool_t, ref.span, .{ .err_is_err = ref });
}

fn catch_parts(b: *Body, ref: *hir.Expr) ?CatchParts {
    if (ref.ty.data != .error_union) return null;
    const eu = ref.ty.data.error_union;
    return .{
        .failed = failure_test(b, ref),
        .failure = mk_at(b, b.tt().any_error(), ref.span, .{ .err_code = ref }),
        .success = mk_at(
            b, eu.payload, ref.span, if (eu.payload.data in .{ .void_, .noreturn }) .undef else .{ .err_value = ref }
        ),
    };
}

// e catch b / e catch |err| b
// try x 就是 x catch |err| return err：错误返回追踪、errdefer 照显式的写法
pub fn try_expr(b: *Body, n: *ast.Node, value: *ast.Node, expected: ?*Type) *hir.Expr {
    if (b.defer_depth > 0) {
        rep(b, "S013", n.span, $"'try' can't leave a 'defer' block; handle the error with 'catch'");
        shadow_expr(b, value);
        return error_expr(b, n.span);
    }
    if (b.func != null and b.paste == null) { // 贴进来的函数体里，return 出的是那段体
        const f = b.func;
        const ret = f.ty.!.data.function.ret;
        if (ret.data != .error_union) {
            const v = check(b, value, expected);
            if (b.returns != null and v.ty.data == .error_union) { // 试查 lambda 的体、推它的结果类型：有 try 的是 !T
                b.returns.fails = true;
                return mk(b, v.ty.data.error_union.payload, n.span, .undef);
            }
            if (is_err(ret) and v.ty.data == .error_union) // 结果类型写错了（说过了）、占位实例里算不出来
                return mk(b, v.ty.data.error_union.payload, n.span, .undef);
            const choice = v.ty.data == .union_ and v.ty.data.union_.choice; // 普通的联合：不是错误，也不能隐式传出去
            if (!is_err(v.ty) and v.ty.data != .error_union and !choice) { // 不会出错的值：try 多余（给改法），值照常用
                if (each_may_fail(b, n, v)) return v;
                rep(
                    b, "S002", n.span,
                    $"'try' needs an error union, found {tname(b, v.ty)}: this can't fail, drop the 'try'"
                );
                fix(b, "drop the 'try' (this can't fail)", .{ .begin = n.span.begin, .end = value.span.begin }, "");
                return v;
            }
            if (!is_err(v.ty)) {
                // lambda 的结果照收它的那个参数的类型来，自己写不了
                if (f.decl.ret == null) rep(
                    b, "S002", n.span,
                    $"'try' passes the error on, but what this lambda is given to takes one that gives {tname(b, ret)}: handle it here with 'catch', or let that parameter be 'Fn(…) !{tname(b, ret)}'"
                ) else rep(
                    b, "S002", n.span,
                    $"'try' passes the error to the caller, but '{f.display}' can't return one: handle it with 'catch', or write its result as '!{tname(b, ret)}'"
                );
                // 写了结果类型的：在它前面加个叹号。调它的地方跟着要处理错误，所以只当猜测
                if (f.decl.ret) |r| if (f.unit == b.x.c.unit)
                    b.x.c.guess(
                        "let it return the error",
                        .{ .unit = f.unit, .begin = r.span.begin, .end = r.span.begin },
                        "!"
                    );
            }
            return error_expr(b, n.span);
        }
    }
    const al = b.al();
    const name = "__try_err"; // 源码里写不出来的名字不会撞
    // 合成的名字（用处和捕获）不占源码的位置：宽度是 0，代码索引不记它们（以前 span 是整个 try 表达式：语义着色里整句话成了一个
    // “只读变量”的记号，盖在里面真正的名字上，编辑器里 #expect、运算符、括号这些的颜色都不对）
    var none = n.span;
    none.end = none.begin;
    const used = mem.create(al, ast.Node);
    used.* = .{ .span = none, .data = .{ .ident = name } };
    const ret = mem.create(al, ast.Node);
    ret.* = .{ .span = n.span, .data = .{ .return_expr = used } };
    const cap = mem.create(al, ast.Capture);
    cap.* = .{ .name, .span = none };
    b.proved.clear();
    const out = catch_expr(b, n, .{ .lhs = value, .rhs = ret, .capture = cap, .op_span = n.span }, expected);
    // try #expect(x != null)：没过就带着错误出去了，往下 x 不是空的（同 if (x == null) return）
    if (value.data is .builtin_call x and x.name == "expect") b.facts.append_slice(al, b.proved.items);
    return out;
}

pub fn catch_expr(b: *Body, n: *ast.Node, c: ast.Catch, expected: ?*Type) *hir.Expr {
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const tt = b.tt();
    const dropped = b.dropping == n; // _ = f() catch |e| { … }：值反正不要，块不用给
    b.dropping = null;
    const first_diag = b.x.c.w.diags.items.len;
    if (c.lhs.data == .call) b.call_want = .{ .call = c.lhs, .ty = expected }; // 只给 lambda 的结果推类型用，不往上面转
    const a = check(b, c.lhs, if (is_fn_box(c.lhs) or ops.made_by_name(c.lhs)) expected else null);
    if (c.lhs.data == .comptime_expr) if (known_catch(b, n, c, a)) |r| return r;
    const tmp = hidden_local(b, "__res", a.ty, c.lhs.span);
    tmp.once = true;
    const parts = catch_parts(b, local_ref(b, tmp, c.lhs.span));
    if (parts == null) {
        if (!is_err(a.ty)) {
            // try f() catch 0：try 已经把错误交出去了，catch 再没有可接的
            const tried = c.lhs.data == .try_expr;
            const hint = if (a.ty.data == .optional) ": use '??' to handle null"
                else if (a.ty.data == .union_
                    and a.ty.data.union_.choice) ": use 'switch' or 'if ... is ...' to handle the alternatives"
                else if (tried) ": the 'try' before it already returned the error; write one of the two, 'f() catch other' to handle it here"
                else "";
            const is_try = c.op_span.begin == n.span.begin and c.op_span.end == n.span.end; // try x 就是 x catch |err| return err
            if (is_try and hint.len == 0) { // 不会出错的：try 多余，值照常用
                if (each_may_fail(b, n, a)) return a;
                rep(
                    b, "S002", n.span,
                    $"'try' needs an error union, found {tname(b, a.ty)}: this can't fail, drop the 'try'"
                );
                fix(b, "drop the 'try' (this can't fail)", .{ .begin = n.span.begin, .end = c.lhs.span.begin }, "");
                return a;
            } else if (is_try) {
                rep(b, "S002", n.span, $"'try' needs an error union, found {tname(b, a.ty)}{hint}");
            } else {
                if (c.lhs.data is .binary x) if (x.op == .question2) { // a ?? f() catch g：catch 接的是整个 a ?? f()
                    const w = b.x.c.w;
                    const right = x.rhs.span;
                    if (w.diags.items.len > first_diag) {
                        const d = &w.diags.items[^1].span;
                        if (d.begin != right.begin or d.end != right.end) return a; // 右边里面有别的错：先说那个
                        w.drop_since(first_diag, b.at(right)); // “可能是错误”的那条说的是同一件事
                    }
                    rep(
                        b, "S002", c.op_span,
                        $"this 'catch' takes all of '{b.x.c.span_text(b.at(c.lhs.span))}', and '??' wants a plain value on its right: put the two together, 'a ?? (f() catch …)'"
                    );
                    b.x.c.w.fix("put the right side in parentheses", &.{
                        .{ .span = b.at(.{ .begin = x.rhs.span.begin, .end = x.rhs.span.begin }), .text = "(" },
                        .{ .span = b.at(.{ .begin = n.span.end, .end = n.span.end }), .text = ")" }
                    });
                    return a;
                };
                rep(b, "S002", c.op_span, $"'catch' needs an error union on the left, found {tname(b, a.ty)}{hint}");
            }
            if (tried) { // 留下 catch：去掉 try
                fix(
                    b,
                    "drop the 'try' (the 'catch' handles the error)",
                    .{ .begin = c.lhs.span.begin, .end = c.lhs.data.try_expr.span.begin },
                    ""
                );
            } else if (hint.len == 0) { // 不会出错的值：删掉 try / catch 那一截
                if (is_try)
                    fix(b, "drop the 'try' (this can't fail)", .{ .begin = n.span.begin, .end = c.lhs.span.begin }, "")
                else fix(b, "drop the 'catch' (this can't fail)", .{ .begin = c.lhs.span.end, .end = n.span.end }, "");
            } else if (a.ty.data == .optional) { // !?T 改成 ?T 以后：try x、x catch …（catch null 也是）留下 ?T
                if (is_try)
                    fix(
                        b,
                        "drop the 'try' (this can't fail; it stays optional)",
                        .{ .begin = n.span.begin, .end = c.lhs.span.begin },
                        ""
                    )
                else fix(
                    b,
                    "drop the 'catch' (this can't fail; it stays optional)",
                    .{ .begin = c.lhs.span.end, .end = n.span.end },
                    ""
                );
            }
        }
        // LSP：左边不对（占位的类型）右边也试查，里面的名字要着色、能跳；catch |e| 的 e 当任意的错误声明好
        if (c.capture) |cap| {
            var caps = [_]ast.Capture{cap.*};
            const cap_types = [_]?*Type{tt.any_error()};
            shadow(b, c.rhs, false, caps[0..], cap_types[0..]);
        } else {
            shadow_expr(b, c.rhs);
        }
        return error_expr(b, n.span);
    }
    const payload = parts.success.ty;
    const pre = new_block(b, n.span);
    if (payload.data == .noreturn and gives_error(a))
        pre.stmts.push(b.al(), st(b, c.lhs.span, .{ .err_trace = starts(b) }));
    pre.stmts.push(b.al(), var_stmt(b, c.lhs.span, tmp, a));
    if (payload.data == .noreturn) return only_fails(b, n, c, pre, parts.failure, expected);
    // 显式返回的失败支没有合流值。照语句检查捕获和 return，成功支只读一次临时结果。
    const exits = c.rhs.data == .return_expr;
    const hint: hir.Hint = if (exits and c.capture != null) .unlikely else branch_hint(b, c.rhs);
    if (payload.data == .void_ or exits or c.rhs.data == .block) {
        b.catch_depth += 1;
        const eb = handled(
            b, c.lhs, c.rhs.span,
            if (c.capture) |cap| st(b, c.rhs.span, .{ .block = capture_body(b, c.rhs, cap, parts.failure) })
                else branch(b, c.rhs)
        );
        b.catch_depth -= 1;
        const unused = dropped and payload.data != .void_ and !resource_type(payload); // 有 deinit 的丢了就漏了：照旧报
        if (payload.data != .void_ and !unused and !diverges(eb) and !b.x.c.w.broken_within(b.at(c.rhs.span))) {
            rep(
                b, "S002", c.rhs.span,
                $"a branch used as a value must provide an expression or leave with return, break or continue (a block has no value of its own: set a 'var' inside it)"
            );
        }
        pre.stmts.push(
            b.al(),
            st(b, n.span, .{ .if_ = .{
                .cond = hinted(b, parts.failed, hint, .none, c.op_span),
                .then = eb,
                .otherwise = null
            } })
        );
        if (unused) return stmt_expr(b, tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
        const value = parts.success;
        return stmt_expr(b, payload, n.span, pre, value);
    }
    b.push_scope();
    const eb = new_block(b, c.rhs.span);
    if (c.capture) |cap| bind_capture(b, cap, parts.failure, eb);
    // x catch null、要的是 ?T 的地方：结果是 ?T
    const want_opt = expected != null and expected.data == .optional and expected.data.optional == payload;
    const to_opt = a.ty.data == .error_union and payload.data != .optional and (c.rhs.data == .null_lit or want_opt);
    b.catch_depth += 1;
    const wide = if (to_opt) tt.optional(payload) else as_choice(expected, payload);
    const bv = check(b, c.rhs, wide ?? payload);
    b.catch_depth -= 1;
    if (dropped and bv.ty.data == .void_ and !resource_type(payload)) { // _ = f() catch |e| log(e)：值反正不要，右边做一件事就行
        b.pop_scope();
        eb.stmts.push(b.al(), st(b, c.rhs.span, .{ .expr = bv }));
        const failed = handled(b, c.lhs, c.rhs.span, st(b, c.rhs.span, .{ .block = eb }));
        const cond = hinted(b, parts.failed, hint, .none, c.op_span);
        pre.stmts.push(
            b.al(),
            st(b, n.span, .{ .if_ = .{ .cond, .then = failed, .otherwise = null } })
        );
        return stmt_expr(b, tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    }
    const res_t = wide ?? peer_slice(b, payload, bv);
    var r = handled_value(b, c.lhs, c.rhs.span, eb, coerce(b, bv, res_t));
    b.pop_scope();
    if (eb.stmts.items.len != 0) r = mk_at(b, r.ty, r.span, .{ .stmt_expr = .{ .body = eb, .value = r } });
    const val = coerce(b, parts.success, res_t);
    const res = mk(b, res_t, n.span, .{ .if_expr = .{
        .cond = hinted(b, parts.failed, hint, .none, c.op_span),
        .then = r,
        .otherwise = val
    } });
    return stmt_expr(b, res_t, n.span, pre, res);
}

// 要的是“几种之一”、左边的值正是其中一种：两边都照它来（要 f64 | Fault 的地方写 parse_float(f64, s) catch Fault.value、x ?? "没有"）
fn as_choice(expected: ?*Type, payload: *Type) ?*Type {
    const t = expected ?? return null;
    if (t.data != .union_ or !t.data.union_.choice) return null;
    return if (t.data.union_.variants.items.any(|v| => v.payload == payload)) t else null;
}

// comptime a catch |e| b：a 是编译期算好的——成功就是那个常量；失败只剩 b，e 是哪个错误编译期就知道。算不出来的是 null
fn known_catch(b: *Body, n: *ast.Node, c: ast.Catch, a: *hir.Expr) ?*hir.Expr {
    if (a.data is .err_wrap_ok x) {
        const v = x ?? return null; // !void：没有值可给，照常
        if (!is_constant(v)) return null;
        if (c.capture) |cap| { // 不走的那边：里面的名字照样算用过、能着色
            var caps = [_]ast.Capture{cap.*};
            const cap_types = [_]?*Type{b.tt().any_error()};
            shadow(b, c.rhs, false, caps[0..], cap_types[0..]);
        } else skip_node(b, c.rhs);
        return v;
    }
    const e = (if (a.data is .err_wrap_err x) x else null) ?? return null;
    if (!is_constant(e)) return null;
    b.push_scope();
    defer b.pop_scope();
    const pre = new_block(b, n.span);
    if (c.capture) |cap| {
        const code = coerce(b, e, b.tt().any_error());
        bind_capture(b, cap, code, pre);
        if (!cap.destructure and cap.name != "_" and is_constant(code)) {
            if (b.find_local(cap.name)) |l| b.const_inits.put(b.al(), l, code);
        }
    }
    const payload = a.ty.data.error_union.payload;
    const v = check(b, c.rhs, payload);
    if (v.ty.data == .noreturn or leaves(c.rhs)) {
        pre.stmts.push(b.al(), st(b, n.span, .{ .expr = v }));
        return stmt_expr(b, payload, n.span, pre, mk(b, payload, n.span, .undef));
    }
    const r = coerce(b, v, payload);
    return if (is_constant(r)) r else stmt_expr(b, payload, n.span, pre, r);
}

// 错误处理完了、接着往下走：记着的来路、附着的那句话都不要了。不然后面交出去的存着的错误（事件循环的结果、另一个线程的）接在它后面，
// main 打出来说的是早就处理掉的那个文件（2026-12-30）。from 是给出错误的那个表达式：从变量里取出来的不算（在路上的不一定是它）；
// return、break 走掉的也不用——换一个错误交出去的沿用原来的来路
pub fn handled(b: *Body, from: *const ast.Node, at: ast.Span, branch: *hir.Stmt) *hir.Stmt {
    if (!calls(from) or diverges(branch)) return branch;
    const blk = new_block(b, at);
    blk.stmts.push(b.al(), branch);
    blk.stmts.push(b.al(), st(b, at, .{ .err_trace = .handled }));
    return st(b, at, .{ .block = blk });
}

// 同上，处理的那支是个值：算好它（里面可能要问刚才的错误说了什么）再清。into 是这一支先做的几句
pub fn handled_value(b: *Body, from: *const ast.Node, at: ast.Span, into: *hir.Block, v: *hir.Expr) *hir.Expr {
    if (!calls(from) or v.ty.data == .noreturn or is_err(v.ty) or v.ty.is_untyped()) return v;
    const done = st(b, at, .{ .err_trace = .handled });
    if (is_constant(v) or v.data in .{ .undef, .local }) {
        into.stmts.push(b.al(), done);
        return v;
    }
    if (v.ty.data == .void_) {
        into.stmts.push(b.al(), st(b, at, .{ .expr = v }));
        into.stmts.push(b.al(), done);
        return mk(b, v.ty, at, .undef);
    }
    const kept = hidden_local(b, "__handled", v.ty, at);
    into.stmts.push(b.al(), var_stmt(b, at, kept, v));
    into.stmts.push(b.al(), done);
    return local_ref(b, kept, at);
}

fn calls(from: *const ast.Node) bool {
    return from.data in .{ .call, .builtin_call };
}

/// 现造的错误从头记；catch 里换成的沿用被处理的那个的来路
pub fn starts(b: *const Body) hir.Trace {
    return if (b.catch_depth == 0) .begin else .along;
}

// self.fail(error.bad_digit)：给只会失败的函数一个写明的错误——这个错误就是从这里开始的，来路从这一行记起
// （里面只是 return e，看不出是新的还是接着往外交的）
pub fn gives_error(e: *const hir.Expr) bool {
    if (e.data is .call c) for x in c.args { if (x.data == .error_const) return true; }
    return false;
}

// 左边是 !noreturn（只会失败）：右边总要跑，没有成功的那一支。try fail() 以后走不到，所以能放在要值的地方
fn only_fails(
    b: *Body,
    n: *ast.Node,
    c: ast.Catch,
    pre: *hir.Block,
    failure: *hir.Expr,
    expected: ?*Type
) *hir.Expr {
    const tt = b.tt();
    b.catch_depth += 1;
    defer b.catch_depth -= 1;
    if (c.rhs.data != .return_expr and c.rhs.data != .block) { // fail() catch 0：就是右边的值
        b.push_scope();
        defer b.pop_scope();
        if (c.capture) |cap| bind_capture(b, cap, failure, pre);
        var v = check(b, c.rhs, expected);
        if (expected) |t| v = coerce(b, v, t) else if (v.ty.is_untyped()) { // 没有成功的那一支给类型
            const as_t = if (v.ty.data == .untyped_int) "i32" else "f64";
            rep(
                b, "S006", c.rhs.span,
                $"the left side only fails, so this number has no type to land on: give the variable one, or write '@as({as_t}, …)'"
            );
            return error_expr(b, n.span);
        }
        return stmt_expr(b, v.ty, n.span, pre, v);
    }
    const eb = if (c.capture) |cap| st(b, c.rhs.span, .{ .block = capture_body(b, c.rhs, cap, failure) })
        else branch(b, c.rhs);
    pre.stmts.push(b.al(), eb);
    const t = if (diverges(eb)) tt.noreturn_t else tt.void_t;
    return stmt_expr(b, t, n.span, pre, mk(b, t, n.span, .undef));
}

// s.before("=") ?? …：没有分隔符时它给整个（after 给空的），不是 null；要分得清有没有的是 split_once
fn never_null(b: *Body, a: *const hir.Expr) []const u8 {
    const c = if (a.data is .call x) x else return "";
    const own = c.callee.symbol;
    if (!own.starts_with("std.core.text.str.")) return "";
    const name = own.after_last(".");
    if (!(name in .{ "before", "after", "before_last", "after_last" })) return "";
    const one = if (name.ends_with("_last")) "split_last" else "split_once";
    return fmt.alloc_print(
        b.al(),
        $" ({if (name.starts_with("before")) "the whole text" else "an empty one"} when the separator isn't there); '{one}' is null then, with '.head' and '.tail'"
    );
}

// a ?? b：a 没有值时是 b（b 可以是 return / continue 这类走不到后面的，也可以是同样的 ?T）；a 只算一次
pub fn coalesce_expr(b: *Body, n: *ast.Node, bin: ast.Binary, expected: ?*Type = null) *hir.Expr {
    return coalesce(b, n, bin, null, expected);
}

// 给了 pointed 的是 &(x ?? …)：x 是放得住的位置、右边离开（return、break……）时，给出指着 x 里面那个值的指针，pointed 记成真；
// 别的照常给值（再取地址的是一份临时的拷贝）
pub fn coalesce(b: *Body, n: *ast.Node, bin: ast.Binary, pointed: ?*bool, expected: ?*Type = null) *hir.Expr {
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const tt = b.tt();
    const a = check_optional(b, bin.lhs);
    if (a.ty.data != .optional) {
        if (!is_err(a.ty)) {
            const failing = a.ty.data == .error_union;
            // f() ?? x，f 给的是 !?T：try f() ?? x 就是先取出来再判空
            const inside = failing and a.ty.data.error_union.payload.data == .optional;
            const hands = inside and b.func != null and b.func.ty.!.data.function.ret.data == .error_union;
            const hint = if (hands) ": take it out of the error first, 'try x ?? …' (or handle the error with 'catch')"
                else if (failing) ": handle the error first with 'catch'"
                else fmt.alloc_print(b.al(), $": it always has a value{never_null(b, a)}");
            rep(b, "S002", bin.op_span, $"'??' needs an optional on the left, found {tname(b, a.ty)}{hint}");
            if (hands)
                fix(b, "put 'try' in front", .{ .begin = bin.lhs.span.begin, .end = bin.lhs.span.begin }, "try ");
            // 空了用右边那个是不是真的不要了（空的文字、0 另外判断）由写的人看：猜的
            if (!failing) b.x.c.guess("remove '?? …'", b.at(.{ .begin = bin.lhs.span.end, .end = n.span.end }), "");
        }
        shadow_expr(b, bin.rhs);
        return error_expr(b, n.span);
    }
    const ot = a.ty;
    // 编译期就知道左边有没有、右边离开的（const t = comptime #attr(…) ?? continue;）：有就是那个常量；没有就只剩右边，
    // 后面的语句在这个实例上不查（push_stmts）
    if (leaves(bin.rhs) and is_constant(a)) {
        const at = b.at(n.span);
        const known = ct_eval(b, mk(b, tt.bool_t, n.span, .{ .opt_has = a }), at, true);
        if (known) |k| if (k.data is .bool_ has) {
            const inner = ot.data.optional;
            if (!has) {
                const pre = new_block(b, n.span);
                pre.stmts.push(b.al(), st(b, n.span, .{ .expr = check(b, bin.rhs, inner) }));
                return stmt_expr(b, inner, n.span, pre, mk(b, inner, n.span, .undef));
            }
            if (ct_eval(b, mk(b, inner, n.span, .{ .opt_value = .{ .opt = a, .checked = false } }), at, true)) |v| {
                skip_node(b, bin.rhs);
                return v;
            }
        };
    }
    if (pointed) |p| if (leaves(bin.rhs) and is_place(a) and ot.data.optional.data != .function) {
        p.* = true;
        const pre = new_block(b, n.span);
        const at = addr_of(b, a, bin.lhs.span);
        const l = hidden_local(b, "__place", at.ty, bin.lhs.span);
        pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, l, at));
        const x = mk(b, ot, bin.lhs.span, .{ .deref = local_ref(b, l, bin.lhs.span) });
        const hint = branch_hint(b, bin.rhs);
        const y = check(b, bin.rhs, ot.data.optional);
        const has = hinted(b, mk(b, tt.bool_t, n.span, .{ .opt_has = x }), .none, hint, bin.op_span);
        const none = mk(b, tt.bool_t, n.span, .{ .unary = .{ .op = .not, .operand = has } });
        pre.stmts.push(
            b.al(),
            st(b, n.span, .{ .if_ = .{ .cond = none, .then = st(b, n.span, .{ .expr = y }), .otherwise = null } })
        );
        const v = addr_of(
            b,
            mk(b, ot.data.optional, n.span, .{ .opt_value = .{ .opt = x, .checked = false } }),
            n.span
        );
        return stmt_expr(b, v.ty, n.span, pre, v);
    };
    const tmp = hidden_local(b, "__opt", ot, bin.lhs.span);
    tmp.once = true;
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, bin.lhs.span, tmp, a));
    if (bin.rhs.data == .error_lit and ot.data.optional.data != .error_set and ot.data.optional.data != .error_union) {
        // x ?? error.name（Zig 的 orelse error.name 靠返回类型落地）：这里要写明是返回它
        rep(
            b, "S002", bin.rhs.span,
            $"an error isn't a value to use instead: to fail here, return it — '?? return error.{bin.rhs.data.error_lit}'"
        );
        fix(b, "return the error", .{ .begin = bin.rhs.span.begin, .end = bin.rhs.span.begin }, "return ");
        return mk(b, ot.data.optional, n.span, .undef);
    }
    const hint = branch_hint(b, bin.rhs); // ?? 的块第一句的 #branch_hint：没有值那边
    // x ?? null 还是可空的；x 是 ??T 时去掉外面一层，null 是里面那层的
    const still = gives_null(bin.rhs) and ot.data.optional.data != .optional;
    // 右边是 if / switch：左边的类型只当提示（同接着的 else if），几支合出自己的类型——可写的切片 ?? if (…) "a" else "b"
    if (!still and bin.rhs.data in .{ .if_expr, .switch_expr }) b.only_hint = bin.rhs;
    const wide = as_choice(expected, ot.data.optional);
    var y = check(b, bin.rhs, if (still) ot else wide ?? ot.data.optional);
    const has = hinted(
        b,
        mk(b, tt.bool_t, n.span, .{ .opt_has = local_ref(b, tmp, bin.lhs.span) }),
        .none,
        hint,
        bin.op_span
    );
    var res: *hir.Expr = undefined;
    // 右边也可能没有：结果还是可空的（接着 ??）。两边里面的只差 const 时取 const 的
    if (if (y.ty.data == .optional) peer_type(b, ot, y.ty) else null) |both| {
        res = mk(b, both, n.span, .{ .if_expr = .{
            .cond = has,
            .then = coerce(b, local_ref(b, tmp, bin.lhs.span), both),
            .otherwise = coerce(b, y, both)
        } });
    } else {
        const res_t = wide ?? peer_slice(b, ot.data.optional, y);
        y = coerce(b, y, res_t);
        const v = coerce(
            b,
            mk(b, ot.data.optional, n.span, .{ .opt_value = .{
                .opt = local_ref(b, tmp, bin.lhs.span),
                .checked = false
            } }),
            res_t
        );
        res = mk(b, res_t, n.span, .{ .if_expr = .{ .cond = has, .then = v, .otherwise = y } });
    }
    return stmt_expr(b, res.ty, n.span, pre, res);
}

// 当值用时有一支写着 null（a ?? if (c) v else null）：?? 的右边是这种的，结果还是 ?T
fn gives_null(n: *const ast.Node) bool {
    return switch (n.data) {
        .null_lit => true,
        .if_expr => |i| gives_null(i.then) or (if (i.otherwise) |e| gives_null(e) else false),
        .switch_expr => |s| seq.items(s.prongs).any(|p| => if (p.body) |x| gives_null(x) else false),
        else => false,
    };
}

// 右边一定离开的写法：return、break、continue、unreachable（块里最后一句也算）
pub fn leaves(n: *const ast.Node) bool {
    return switch (n.data) {
        .return_expr, .break_expr, .continue_expr, .unreachable_lit => true,
        .builtin_call => |c| c.name == "compile_error", // comptime #attr(f, Pb) ?? #compile_error("…")
        .block => |blk| blk.stmts.len != 0 and leaves(blk.stmts[^1]),
        else => false,
    };
}

// error.x：随写随有，全程序一张表里的编号；类型是 anyerror
pub fn error_lit(b: *Body, n: *ast.Node, name: []const u8, expected: ?*Type) *hir.Expr {
    if (probing(b.x.c, name)) { // LSP 的补全：error.探针
        probe_errors(b.x.c);
        return error_expr(b, n.span);
    }
    if (expected != null and (expected.data == .enum_ or (expected.data == .union_ and expected.data.union_.choice))) {
        rep(
            b, "S002", n.span,
            $"'error.{name}' is an error, not a member of {tname(b, expected)}: return it from a '!T' function, or write '.{name}'"
        );
        return error_expr(b, n.span);
    }
    b.x.c.w.note_error(name);
    if (b.x.c.w.opts.index != null)
        index_builtin(
            b.x.c,
            .{ .unit = b.x.c.unit, .begin = n.span.end - name.len as u32, .end = n.span.end },
            fmt.alloc_print(b.al(), $"error.{name}"),
            .enum_member,
            b.x.c.w.error_decls.get(name) ?? .{}
        );
    if (b.x.c.w.named_errors.put(b.al(), name)) check_name(b.x.c, name, b.at(n.span), "error", false);
    return mk(b, b.tt().any_error(), n.span, .{ .error_const = name });
}

// return / break / continue / unreachable 当表达式（x ?? return null、catch break）：值是 noreturn
pub fn diverging(b: *Body, n: *ast.Node) *hir.Expr {
    const tt = b.tt();
    const blk = new_block(b, n.span);
    if (stmt(b, n)) |s| blk.stmts.push(b.al(), s);
    return stmt_expr(b, tt.noreturn_t, n.span, blk, mk(b, tt.noreturn_t, n.span, .undef));
}

// catch 和 ?? 等分支用作表达式时，语句体必须在产生值之前退出。
pub fn branch_exit(b: *Body, n: *ast.Node, blk: ast.Block) *hir.Expr {
    const body = block(b, n, blk.stmts);
    const whole = hir.Stmt{ .span = b.at(n.span), .data = .{ .block = body } };
    if (diverges(&whole))
        return stmt_expr(b, b.tt().noreturn_t, n.span, body, mk(b, b.tt().noreturn_t, n.span, .undef));
    // 里面有一句没读进来（break 值;）：那里已经报了
    if (!b.x.c.w.broken_within(b.at(n.span))) rep(
        b, "S002", n.span,
        $"a branch used as a value must provide an expression or leave with return, break or continue (a block has no value of its own: set a 'var' inside it)"
    );
    return error_expr(b, n.span);
}

// try 一列各自可能出错的（[]!T，tasks.parallel_map 会失败的函数给的）：不是整个会失败
fn each_may_fail(b: *Body, n: *ast.Node, v: *hir.Expr) bool {
    const one = if (v.ty.data is .slice s) s.elem else return false;
    if (one.data != .error_union) return false;
    rep(
        b, "S002", n.span,
        $"'try' needs an error union, found {tname(b, v.ty)}: each of them may have failed, not the whole; look at them one by one: 'for r in rs {{ const v = try r; … }}'"
    );
    return true;
}
