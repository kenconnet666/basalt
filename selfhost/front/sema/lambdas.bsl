//*
lambda 和函数当值：捕获、收进 Fn 的闭包、*fn 的转接，调一个值；@inline 的和收回调的函数贴进调用处。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{find_word};
import .lent;
import .stale;
import .hir;
import .types;
import .spelling;
import .code_index;

// lambda 的体是单独的一段（单独的 Body），外层的局部变量经上下文拿：上下文的第 j 个字段是 captured[j] 的地址
pub const Frame = struct {
    ctx: ?*hir.Local, // 没有的是交给 *fn 的（C 的函数指针，不能捕获）
    ctx_type: ?*Type, // 上下文的结构体
    captured: RawList(*hir.Local) = .{},
    boxed: bool = false, // #fn_box：只能用列出来的（一开始就在 captured 里，字段是拷来的值，改不了）
};

// 这个 lambda（或者包着它的）正是 const name = |…| => … 的初值，没写类型
pub fn names_itself(b: *const Body, name: []const u8) bool {
    var p: ?*const Body = b; // 推结果类型时体就在写它的那一段里试查（own_lambda_type）
    while (p) |o| {
        if (o.naming == name) return true;
        p = o.parent;
    }
    return false;
}

// 外层（写这个 lambda 的那些段）有没有叫 name 的局部变量
pub fn has_outer(b: *const Body, name: []const u8) bool {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name) != null) return true;
        p = o.parent;
    }
    return false;
}

// 这一段自己作用域里有没有 l
pub fn owns(b: *const Body, l: *const hir.Local) bool {
    for e in b.names.items {
        if (e.local == l) return true;
    }
    return false;
}

// 外层的局部变量：从里往外找；找到了按这一段到它那一段之间的 lambda 一层层捕获
pub fn outer_local(b: *Body, name: []const u8, span: ast.Span) ?*hir.Expr {
    var p = b.parent;
    while (p) |o| {
        if (o.find_local(name)) |l| {
            l.used = true;
            if (o.ct_values.get(l)) |v| return mk(b, v.ty, span, v.data); // 没定类型的常量：直接是值，不用捕获
            return place_in(b, l, span);
        }
        p = o.parent;
    }
    return null;
}

// l 在 b 这一段里怎么拿：自己的就是它，外层的经上下文（捕获一律取地址，改了外面看得见）
pub fn place_in(b: *Body, l: *hir.Local, span: ast.Span) *hir.Expr {
    if (owns(b, l) or b.frame == null) return local_ref(b, l, span);
    code_index.index_captured(b, span, l); // 经上下文拿的：结果不是 .local，登记时认不出，这里按原来的变量登记
    if (is_err(l.ty)) { // 声明它的那句已经报过错：没有类型，抓不了
        l.used = true;
        return error_expr(b, span);
    }
    const fr = b.frame;
    const ctx = fr.ctx;
    if (ctx == null) {
        rep(
            b, "S002", span,
            $"this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '{l.name}': hand it over with the value the lambda is given ('.{{ .{l.name}, … }}'), or take the function as 'Fn(…)', which keeps what it uses"
        );
        return error_expr(b, span);
    }
    const st_info = fr.ctx_type.!.data.struct_;
    var j: usize = 0;
    while (j < fr.captured.items.len and fr.captured.items[j] != l) j += 1;
    if (fr.boxed) {
        if (j == fr.captured.items.len) {
            rep(b, "S002", span, $"#fn_box keeps only the values it lists; add '{l.name}' to its list");
            return error_expr(b, span);
        }
        const bc = mk(b, fr.ctx_type.!, span, .{ .deref = local_ref(b, ctx, span) });
        return mk(b, st_info.fields.items[j].ty, span, .{ .field = .{ .base = bc, .index = j as u32 } });
    }
    if (j == fr.captured.items.len) {
        fr.captured.push(b.al(), l);
        const ft = b.tt().pointer(l.ty, !l.is_mut, false, false);
        st_info.fields.push(b.al(), .{ .name = l.name, .ty = ft, .span = .{} });
    }
    const pt = st_info.fields.items[j].ty;
    const c = mk(b, fr.ctx_type.!, span, .{ .deref = local_ref(b, ctx, span) });
    const f = mk(b, pt, span, .{ .field = .{ .base = c, .index = j as u32 } });
    return mk(b, l.ty, span, .{ .deref = f });
}

// lambda 里要拆的参数（|.{ .x, .y }|）：参数是一个隐藏的局部变量，体的开头拆
const ParamPattern = struct { cap: *ast.Capture, local: *hir.Local };

// 不知道函数类型的 lambda（调用出错了、占位实例里猜的类型参数）：LSP 时照样试查体——参数当捕获声明（写了类型的按写的），
// 体里用到的外层局部变量、字段、函数照常登记；不开索引时什么都不做
pub fn lambda_untyped(b: *Body, n: *ast.Node, lam: ast.Lambda) *hir.Expr {
    const body = lam.body ?? return error_expr(b, n.span);
    if (b.x.c.w.opts.index == null or b.func == null) return error_expr(b, n.span);
    const caps = mem.alloc(b.al(), ast.Capture, lam.params.len);
    const cap_types = mem.alloc(b.al(), ?*Type, lam.params.len);
    for p, i in lam.params, [0..) {
        caps[i] = p.pattern.*;
        cap_types[i] = if (p.ty) |t| resolve_type(b.ctx(), t) else null;
    }
    shadow_loop_typed(b, body, caps, cap_types);
    return error_expr(b, n.span);
}

// |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获
pub fn lambda(b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type) *hir.Expr {
    return lambda_with(b, n, lam, expected0, null, null);
}

// xs.sort_by(|t| => t.priority)：别的语言里给一个键，这里要的是“前一个排不排在后一个前面”。给出照键比的写法；不是这种情形是 null
fn before_lambda(b: *Body, lam: ast.Lambda, params: []const *Type, ret: *Type) ?[]const u8 {
    if (lam.params.len != 1 or params.len != 2 or params[0] != params[1] or ret.data != .bool_) return null;
    const body = lam.body ?? return null;
    if (body.data is .block) return null;
    const it = lam.params[0].pattern.name;
    if (it.len == 0) return null;
    const key = b.x.c.span_text(b.at(body.span));
    const names: [2][]const u8 = if (b.find_local("a") == null and b.find_local("b") == null) .{ "a", "b" }
        else .{ "x", "y" };
    var out: [2][]const u8 = undefined;
    for *to, name in &out, names {
        var text = List(u8).init(b.al());
        var from: usize = 0;
        while (find_word(key, it, from)) |i| {
            text.append_slice(key[from..i]);
            text.append_slice(name);
            from = i + it.len;
        }
        text.append_slice(key[from..]);
        to.* = text.to_owned_slice();
    }
    const of = field_type(params[0], body, it);
    return if (of != null and types.is_string(of)) fmt.alloc_print(
        b.al(), $"|{names[0]}, {names[1]}| => {out[0]}.compare({out[1]}) < 0"
    )
        else fmt.alloc_print(b.al(), $"|{names[0]}, {names[1]}| => {out[0]} < {out[1]}");
}

// it、it.name、it.user.name 是什么类型（it 的类型是 t）；别的写法看不出来，是 null
fn field_type(t: *Type, n: *const ast.Node, it: []const u8) ?*Type {
    switch (n.data) {
        .ident => |name| return if (name == it) t else null,
        .field => |f| {
            const base = field_type(t, f.base, it) ?? return null;
            const own = if (base.data == .pointer and !base.data.pointer.many) base.data.pointer.elem else base;
            if (own.data != .struct_) return null;
            return own.data.struct_.fields.items[own.data.struct_.field_index(f.name) ?? return null].ty;
        },
        else => return null,
    }
}

// boxed：#fn_box 列出来的局部变量——上下文按值放它们（类型交给 box_ctx），结果的 make_closure 不带上下文，由 #fn_box 接上
pub fn lambda_with(
    b: *Body, n: *ast.Node, lam: ast.Lambda, expected0: ?*Type, boxed: ?[]const *hir.Local, box_ctx: ?**Type
) *hir.Expr {
    const found_expected = expected0 ?? own_lambda_type(b, n, lam);
    if (found_expected == null) {
        rep(
            b, "S006", n.span,
            $"a lambda needs to know its function type here: give the variable a type ('Fn(…) R'), or give every parameter one ('|x: i32| => x + 1')"
        );
        return lambda_untyped(b, n, lam);
    }
    var expected = found_expected;
    if (is_err(expected)) return lambda_untyped(b, n, lam);
    if (expected.data == .error_union) expected = expected.data.error_union.payload; // !Fn(…)、?Fn(…)、!?Fn(…)：按 Fn 查、调用方再包上
    if (expected.data == .optional) expected = expected.data.optional;
    const tt = b.tt();
    var sig: ?*Type = null;
    if (expected.data == .closure) sig = expected.data.closure;
    if (expected.data == .pointer and expected.data.pointer.elem.data == .function) sig = expected.data.pointer.elem;
    const outer_fn = b.func; // 没有的是写在函数外面的（全局的初值、字段的默认值）：没有东西可抓，是个普通的函数
    const s = sig;
    if (s == null) { // 要的不是函数（界面的处理函数要 c.on(…) 造的）
        rep(b, "S002", n.span, $"expected {tname(b, expected0 ?? expected)}, found a lambda");
        spelling.type_note(b, expected);
        return lambda_untyped(b, n, lam);
    }
    const want = s.data.function;
    const in_query = top_body(b).lambda_params.contains(n); // 查询里收全部范围变量的 lambda：没全用上不报
    if (lam.params.len != want.params.len) {
        const plural = if (lam.params.len == 1) "" else "s";
        const both = before_lambda(b, lam, want.params, want.ret);
        const more = if (both) |x| fmt.alloc_print(b.al(), $" (whether the first goes before the second): '{x}'")
            else "";
        rep(
            b, "S010", n.span,
            $"this lambda takes {lam.params.len} parameter{plural}, but here it must take {want.params.len}{more}"
        );
        if (both) |x| b.x.c.fix("compare the two", b.at(n.span), x);
        return error_expr(b, n.span);
    }
    const c_ptr = expected.data != .closure;
    const c = b.x.c;
    c.lambda_count += 1;
    const id = c.lambda_count;
    const decl = mem.create(b.al(), ast.FnDecl);
    const outer = if (outer_fn) |f| f.display else c.src().prefix;
    const outer_symbol = if (outer_fn) |f| f.symbol else fmt.alloc_print(b.al(), $"{c.src().prefix}.$top");
    decl.* = .{ .name = fmt.alloc_print(b.al(), $"{outer}.l{id}"), .name_span = n.span, .body = lam.body };
    const func = mem.create(b.al(), hir.Function);
    func.* = .{
        .decl,
        .display = decl.name,
        .symbol = fmt.alloc_print(b.al(), $"{outer_symbol}.l{id}"),
        .unit = c.unit,
        .home = if (outer_fn) |f| f.home else null,
        .lambda_of = outer_fn
    }; // 跟着所在的函数生成
    var frame = Frame{ .ctx = null, .ctx_type = null };
    var params = List(*hir.Local).init(b.al());
    var ps = List(*Type).init(b.al());
    defer ps.deinit();
    if (!c_ptr) {
        const ctx_t = tt.new_struct();
        const nd = ctx_t.named().!;
        nd.name = fmt.alloc_print(b.al(), $"{func.symbol}.ctx");
        nd.display = fmt.alloc_print(b.al(), $"{func.display} context");
        nd.state = .resolved;
        nd.unit = c.unit;
        const ctx = hidden_local(b, "__ctx", tt.pointer(ctx_t, true, false, false), n.span);
        ctx.is_param = true;
        params.push(ctx);
        ps.push(ctx.ty);
        frame = .{ .ctx, .ctx_type = ctx_t, .boxed = boxed != null };
        if (boxed != null) {
            for l in boxed {
                frame.captured.push(b.al(), l);
                ctx_t.data.struct_.fields.push(b.al(), .{ .name = l.name, .ty = l.ty, .span = .{} });
            }
        }
    }
    const errors = c.w.errors;
    var inner = Body{ .x = b.x, .func, .parent = b, .frame = &frame, .returns = b.trial };
    b.trial = null;
    inner.push_scope();
    var patterns = List(ParamPattern).init(b.al());
    defer patterns.deinit();
    for lp, i in lam.params, [0..) {
        const t = want.params[i];
        if (lp.ty) |tn| {
            const w2 = resolve_type(b.ctx(), tn);
            if (w2 != t and !is_err(w2) and !is_err(t))
                rep(b, "S002", tn.span, $"this parameter is {tname(b, t)} here, not {tname(b, w2)}");
        }
        const cap = lp.pattern;
        if (cap.by_ref) {
            // sort_by(|*x, *y| …)：参数本来就是指针，去掉 * 就是要的
            const why = if (t.data == .pointer) fmt.alloc_print(
                b.al(), $": '{cap.name}' is a {tname(b, t)} already, drop the '*'"
            )
                else " ('|*x|' is for captures of 'for', 'if' and 'switch')";
            rep(b, "S005", cap.span, $"a lambda parameter is a name or a pattern{why}");
            const at = b.at(cap.span);
            const star = b.x.c.span_text(at).index_of_byte('*');
            if (star) |k| b.x.c.fix(
                "remove the '*'",
                .{ .unit = at.unit, .begin = at.begin + k as u32, .end = at.begin + k as u32 + 1 },
                ""
            );
        }
        const l = mem.create(b.al(), hir.Local);
        const pname = if (cap.destructure) fmt.alloc_print(b.al(), $"__arg{i}") else cap.name;
        l.* = .{
            .name = pname,
            .ty = t,
            .span = b.at(cap.span),
            .is_param = true,
            .hidden = cap.destructure,
            .param_index = ps.items.len as u32,
            .used = cap.quiet or in_query
        };
        if (cap.destructure) {
            patterns.push(.{ .cap, .local = l }); // |.{ .x, .y }|：体的开头拆
        } else if (cap.name != "_") {
            inner.names.push(b.al(), .{ .name = cap.name, .local = l });
        }
        params.push(l);
        ps.push(t);
    }
    func.ty = tt.function(ps.items, want.ret);
    func.params = params.to_owned_slice();
    const body_node = lam.body ?? return error_expr(b, n.span);
    const blk = new_block(&inner, body_node.span);
    for pp in patterns.items { destructure(&inner, pp.cap, local_ref(&inner, pp.local, pp.cap.span), blk, false); }
    if (body_node.data == .block) {
        push_stmts(&inner, blk, body_node.data.block.stmts);
        if (inner.returns) |r| r.ends = terminates(st(b, n.span, .{ .block = blk }));
    } else if (picks(body_node, .block) and (inner.returns != null or want.ret.data != .void_)) {
        // |n| => switch (n) { 1 => {}, else => error.odd }：同 { return switch … }
        const back = mem.new(b.al(), ast.Node{ .span = body_node.span, .data = .{ .return_expr = body_node } });
        push_stmts(&inner, blk, &.{back});
        if (inner.returns) |r| r.ends = true;
    } else if (want.ret.data == .void_) {
        if (stmt(&inner, body_node)) |x| blk.stmts.push(b.al(), x); // |x| io.print(…)、|x| => a.n = x：当语句
    } else if (body_node.data is .assign x) { // 要一个值、写了赋值：filter(|x| => x.id = 3) 想的是比较
        const equal = x.op == .eq and want.ret.data == .bool_;
        rep(
            &inner, "S002", body_node.span,
            $"this lambda is to give {tname(b, want.ret)}, and an assignment gives nothing{if (equal) ": to compare write '=='" else ""}"
        );
        if (equal) {
            const at = b.at(.{ .begin = x.lhs.span.end, .end = x.rhs.span.begin });
            b.x.c.fix("write '=='", at, " == ");
        }
        skip_expr(&inner, x.lhs);
        skip_expr(&inner, x.rhs);
        return error_expr(b, n.span);
    } else {
        blk.stmts.push(b.al(), make_return(&inner, body_node.span, expr(&inner, body_node, want.ret)));
    }
    func.body = blk;
    finish_body(&inner, func, n.span, errors);
    func.captured = mem.dupe(b.al(), *hir.Local, frame.captured.items); // 调试信息：抓到的变量按原名看（生成时 debug.captured_vars）
    func.captured_by_value = frame.boxed;
    func.nullable_context = !c_ptr and frame.captured.items.len == 0;
    func.has_errors = c.w.errors > errors;
    c.w.functions.push(c.w.a, func);
    if (c_ptr) return mk(b, expected, n.span, .{ .fn_ref = func });
    if (box_ctx != null) {
        box_ctx.* = frame.ctx_type.!;
        return mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
    }
    if (frame.captured.items.len == 0) return mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = null } });
    // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）。这些地址在一帧里不变，
    // 所以它抓的都在，它就能用：线程、任务拿着它跑到循环外面也行（2027-01-02 以前只活到这一块结束，
    // 循环里起、循环外等的线程读到的是别人的栈槽）
    const ctx_t = frame.ctx_type.!;
    var inits = List(*hir.Expr).init(b.al());
    var deepest: u32 = 1;
    for l, j in frame.captured.items, [0..) {
        if (owns(b, l)) deepest = #max(deepest, l.depth);
        const place = place_in(b, l, n.span);
        inits.push(coerce(b, addr_of(b, place, n.span), ctx_t.data.struct_.fields.items[j].ty));
    }
    const cl = hidden_local(b, "__ctx", ctx_t, n.span);
    cl.framed = true;
    cl.depth = deepest;
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, n.span, cl, mk(b, ctx_t, n.span, .{ .struct_init = inits.to_owned_slice() })));
    const addr = mk(b, tt.pointer(ctx_t, true, false, false), n.span, .{ .addr_of = local_ref(b, cl, n.span) });
    return stmt_expr(b, expected, n.span, pre, mk(b, expected, n.span, .{ .make_closure = .{ .func, .ctx = addr } }));
}

// 外层（自己和写这一段的那些段）叫 name 的局部变量
pub fn any_local(b: *Body, name: []const u8) ?*hir.Local {
    var p: ?*Body = b;
    while (p) |o| {
        if (o.find_local(name)) |l| return l;
        p = o.parent;
    }
    return null;
}

// #fn_box(a, [x, y] |e| => …)：要活得比这一帧长的 lambda。列出来的值按值拷进 a 分配的上下文，上下文前面 16 个字节的头
// 记大小和对齐（#fn_free 只拿到 Fn 也知道还多少）；lambda 里只能用列出来的外层变量；结果是 Fn(…)
// （要知道是哪种：变量的类型、参数），分配失败停下（同 mem.create）
pub fn fn_box(site: *const Site) *hir.Expr {
    const b = site.b;
    const bc = site.bc;
    const expected = site.expected;
    const s = site.n.span;
    const tt = b.tt();
    if (bc.args.len != 2 or bc.keep == null or bc.args[1].data != .lambda) {
        rep(
            b, "S010", s,
            $"#fn_box takes an allocator and a lambda with the values it keeps: '#fn_box(a, [x, y] |e| => …)'"
        );
        return error_expr(b, s);
    }
    var ct: ?*Type = null;
    if (expected != null) {
        var t = if (expected.data == .error_union) expected.data.error_union.payload else expected;
        if (t.data == .optional) t = t.data.optional; // 可空的回调字段：on_click: ?Fn(…)
        if (t.data == .closure) ct = t;
    } else {
        ct = own_lambda_type(b, bc.args[1], bc.args[1].data.lambda); // 参数的类型都写了
    }
    const w = b.x.c.w;
    const ai = mem_allocator(w);
    const a = check(b, bc.args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    if (ai == null or a.ty != ai) {
        const hint = if (ai != null) "" else " (import std.core.mem)";
        rep(b, "S002", bc.args[0].span, $"#fn_box needs a mem.Allocator first, found {tname(b, a.ty)}{hint}");
        return error_expr(b, s);
    }
    const fn_t = ct;
    if (fn_t == null) {
        rep(b, "S006", s, $"#fn_box needs to know its function type here: give the variable a type ('Fn(…) R')");
        return error_expr(b, s);
    }
    var keep = List(*hir.Local).init(b.al());
    defer keep.deinit();
    // lambda 的帧拷了一份
    var vals = List(*hir.Expr).init(b.al());
    for k in bc.keep.names {
        const l = any_local(b, k.name);
        if (l == null) {
            rep(
                b, "S001", k.span,
                $"unknown local '{k.name}' in the list of #fn_box (it keeps values of local variables)"
            );
            return error_expr(b, s);
        }
        l.used = true;
        code_index.index_captured(b, k.span, l);
        keep.push(l);
        vals.push(place_in(b, l, k.span)); // 在这里算（lambda 里的 #fn_box 从外一层的上下文拿）
    }
    var ctx_t: *Type = tt.error_t;
    const made = lambda_with(b, bc.args[1], bc.args[1].data.lambda, fn_t, keep.items, &ctx_t);
    if (is_err(made.ty) or made.data != .make_closure) return error_expr(b, s);
    const it = ai.data.interface_;
    const alloc_slot = it.method_index("alloc") ?? return error_expr(b, s);
    const alloc_sig = iface_slot_sig(w, it, alloc_slot);
    const size = types.type_size(&tt.layout, ctx_t);
    const align = #max(types.type_align(&tt.layout, ctx_t), 16);
    const bytes = tt.pointer(tt.u8_t(), false, true, false);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const p = hidden_local(b, "__box", alloc_sig.data.function.ret, s);
    const ic = mem.create(b.al(), hir.IfaceCall);
    const alloc_args = [_]*hir.Expr{ num(b, s, 16 + size), num(b, s, align) };
    ic.* = .{
        .iface = av,
        .slot = alloc_slot as u32,
        .sig = alloc_sig,
        .args = mem.dupe(b.al(), *hir.Expr, &alloc_args)
    };
    pre.stmts.push(b.al(), var_stmt(b, s, p, mk(b, alloc_sig.data.function.ret, s, .{ .iface_call = ic })));
    // 要不到：停下（同 mem.out_of_memory）
    const why = mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = "out of memory" });
    const stop = st(b, s, .{ .expr = intrinsic(b, tt.noreturn_t, s, .panic, &.{why}) });
    const missing = mk(b, tt.bool_t, s, .{ .unary = .{
        .op = .not,
        .operand = mk(b, tt.bool_t, s, .{ .opt_has = local_ref(b, p, s) })
    } });
    pre.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = missing, .then = stop, .otherwise = null } }));
    // 头：大小、对齐；上下文在头后面，放拷的值
    const raw = mk(b, bytes, s, .{ .opt_value = .{ .opt = local_ref(b, p, s), .checked = false } });
    pre.stmts.push(b.al(), st(b, s, .{ .assign = .{ .lhs = word_at(b, s, raw), .rhs = num(b, s, size) } }));
    pre.stmts.push(
        b.al(),
        st(b, s, .{ .assign = .{ .lhs = word_at(b, s, byte_at(b, s, raw, 8)), .rhs = num(b, s, align) } })
    );
    const ctx_ptr = tt.pointer(ctx_t, false, false, false);
    const cl = hidden_local(b, "__ctx", ctx_ptr, s);
    pre.stmts.push(
        b.al(),
        var_stmt(b, s, cl, mk(b, ctx_ptr, s, .{ .cast = .{ .kind = .ptr_cast, .value = byte_at(b, s, raw, 16) } }))
    );
    const whole = mk(b, ctx_t, s, .{ .deref = local_ref(b, cl, s) });
    pre.stmts.push(
        b.al(),
        st(b, s, .{ .assign = .{ .lhs = whole, .rhs = mk(b, ctx_t, s, .{ .struct_init = vals.to_owned_slice() }) } })
    );
    const cc = mk(b, tt.pointer(ctx_t, true, false, false), s, .{ .cast = .{
        .kind = .slice_to_const,
        .value = local_ref(b, cl, s)
    } });
    const closure = mk(b, fn_t, s, .{ .make_closure = .{ .func = made.data.make_closure.func, .ctx = cc } });
    const res = stmt_expr(b, fn_t, s, pre, closure);
    return if (expected != null and expected != fn_t) coerce(b, res, expected) else res;
}

// #fn_free(a, f)：还回 #fn_box 分配的上下文（头里记着大小和对齐）
pub fn fn_free(site: *const Site) *hir.Expr {
    const b = site.b;
    const bc = site.bc;
    const s = site.n.span;
    const tt = b.tt();
    if (bc.args.len != 2) {
        rep(b, "S010", s, $"#fn_free takes the allocator and the Fn from #fn_box: '#fn_free(a, f)'");
        return error_expr(b, s);
    }
    const w = b.x.c.w;
    const ai = mem_allocator(w);
    const a = check(b, bc.args[0], null);
    const f = check(b, bc.args[1], null);
    if (is_err(a.ty) or is_err(f.ty)) return error_expr(b, s);
    if (ai == null or a.ty != ai) {
        rep(
            b, "S002", bc.args[0].span,
            $"#fn_free needs the mem.Allocator the Fn was boxed with, found {tname(b, a.ty)}"
        );
        return error_expr(b, s);
    }
    if (f.ty.data != .closure) {
        rep(b, "S002", bc.args[1].span, $"#fn_free takes an Fn from #fn_box, found {tname(b, f.ty)}");
        return error_expr(b, s);
    }
    const it = ai.data.interface_;
    const free_slot = it.method_index("free") ?? return error_expr(b, s);
    const free_sig = iface_slot_sig(w, it, free_slot);
    const bytes = tt.pointer(tt.u8_t(), false, true, false);
    const pre = new_block(b, s);
    const av = hoist(b, a, pre, "__alloc");
    const raw = hidden_local(b, "__box", bytes, s);
    const ctx = mk(b, bytes, s, .{ .cast = .{ .kind = .closure_ctx, .value = f } });
    pre.stmts.push(
        b.al(),
        var_stmt(b, s, raw, mk(b, bytes, s, .{ .binary = .{ .op = .sub, .lhs = ctx, .rhs = num(b, s, 16) } }))
    );
    const size = word_at(b, s, local_ref(b, raw, s));
    const align = word_at(b, s, byte_at(b, s, local_ref(b, raw, s), 8));
    const total = mk(b, tt.usize_t(), s, .{ .binary = .{ .op = .add, .lhs = size, .rhs = num(b, s, 16) } });
    const ic = mem.create(b.al(), hir.IfaceCall);
    const free_args = [_]*hir.Expr{ local_ref(b, raw, s), total, align };
    ic.* = .{ .iface = av, .slot = free_slot as u32, .sig = free_sig, .args = mem.dupe(b.al(), *hir.Expr, &free_args) };
    pre.stmts.push(b.al(), st(b, s, .{ .expr = mk(b, free_sig.data.function.ret, s, .{ .iface_call = ic }) }));
    return stmt_expr(b, tt.void_t, s, pre, null);
}

fn num(b: *Body, s: ast.Span, v: u64) *hir.Expr {
    return mk(b, b.tt().usize_t(), s, .{ .int = v as i512 });
}

// p + off（p 是 [*]u8）
fn byte_at(b: *Body, s: ast.Span, p: *hir.Expr, off: u64) *hir.Expr {
    return mk(b, p.ty, s, .{ .binary = .{ .op = .add, .lhs = p, .rhs = num(b, s, off) } });
}

// p 处的一个 usize（头里的大小、对齐）
fn word_at(b: *Body, s: ast.Span, p: *hir.Expr) *hir.Expr {
    const tt = b.tt();
    const word = tt.pointer(tt.usize_t(), false, false, false);
    return mk(b, tt.usize_t(), s, .{ .deref = mk(b, word, s, .{ .cast = .{ .kind = .ptr_cast, .value = p } }) });
}

// 一个函数（具名的、别的模块的、类型上的方法）当值：交给 Fn 的用转接函数，交给 *fn 的是它的地址，没有期望的类型时是 Fn(…) R
pub fn fn_value_of(b: *Body, f: *hir.Function, name: []const u8, span: ast.Span, expected0: ?*Type) *hir.Expr {
    const sig = f.ty ?? return error_expr(b, span);
    if (f.decl.is_comptime and !at_compile_time(b)) {
        rep(
            b, "S019", span,
            $"'{name}' is a 'comptime fn': it runs only while compiling, so there's no function to hand over when the program runs; call it, or write an ordinary 'fn'"
        );
        return error_expr(b, span);
    }
    note_first_call(b, f, span);
    var expected = expected0;
    if (expected != null and expected.data == .optional) expected = expected.data.optional;
    if (expected) |t| {
        if (is_err(t)) return error_expr(b, span);
        if (t.data == .closure) {
            if (t.data.closure != sig) {
                rep(
                    b, "S002", span,
                    $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}{by_pointer(b, sig, t) ?? ""}"
                );
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
        }
        if (t.data == .pointer and t.data.pointer.elem.data == .function) {
            if (t.data.pointer.elem != sig) {
                if (b.recast)
                    return mk(b, b.tt().pointer(sig, t.data.pointer.is_const, false, false), span, .{ .fn_ref = f });
                rep(
                    b, "S002", span,
                    $"expected {tname(b, t)}, found '{name}' of type {tname(b, sig)}{by_pointer(b, sig, t) ?? ""}"
                );
                return error_expr(b, span);
            }
            return mk(b, t, span, .{ .fn_ref = f });
        }
        if (t.data != .anyval) {
            // 它返回的正是这里要的：多半是忘了调它（mem.c_allocator 当参数），不带参数的补一对括号。
            // 不是：多半是实参的次序、个数不对（thread.spawn(worker, .{}) 少了前面的分配器和选项），说这里要的是什么
            const returns = sig.data == .function and sig.data.function.ret == t;
            if (returns) {
                rep(
                    b, "S006", span,
                    $"'{name}' is a function: to use what it returns, call it ('{name}()'); as a value it needs a function type, 'Fn(…) R' or '*fn (…) R'"
                );
            } else {
                rep(
                    b, "S006", span,
                    $"expected {tname(b, t)}, found the function '{name}' (a function is a value only where a function type, 'Fn(…) R' or '*fn (…) R', is expected; to use what it returns, call it)"
                );
            }
            if (returns and sig.data.function.params.len == 0) {
                const at = b.at(span);
                b.x.c.fix("call it", .{ .unit = at.unit, .begin = at.end, .end = at.end }, "()");
            }
            return error_expr(b, span);
        }
    }
    return mk(b, b.tt().closure(sig), span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
}

// 具名函数交给 Fn：在用到的模块里生成 f.fn(ctx, …) { return f(…); }（每个模块一份）
fn thunk_for(b: *Body, f: *hir.Function) *hir.Function {
    const c = b.x.c;
    if (c.thunks.get(f)) |t| return t;
    const t = mem.create(b.al(), hir.Function);
    t.* = .{
        .decl = f.decl,
        .display = f.display,
        .symbol = fmt.alloc_print(b.al(), $"{f.symbol}.fn"),
        .unit = c.unit,
        .home = f.home,
        .udas = f.udas,
        .thunk_of = f
    }; // 属性跟着（#attr(f, T)）；跟着原函数生成
    const at = f.decl.name_span;
    forwards(b, t, f.ty.!, .{ .unit = f.unit, .begin = at.begin, .end = at.end }, |_, args| => .{
        .call = .{ .callee = f, .args }
    });
    c.thunks.put(b.al(), f, t);
    return t;
}

/// 函数指针（*fn (…) R 的变量）交给 Fn：上下文就是那个指针，生成的转接函数经它调（一种签名一份）。不分配、也不指着谁的栈
pub fn closure_of_pointer(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    if (e.data is .fn_ref f)
        return mk_at(b, to, e.span, .{ .make_closure = .{ .func = thunk_for(b, f), .ctx = null } });
    const c = b.x.c;
    const sig = to.data.closure;
    const known = c.pointer_thunks.get(sig);
    const t = known ?? mem.create(b.al(), hir.Function);
    if (known == null) {
        const decl = mem.create(b.al(), ast.FnDecl);
        decl.* = .{ .name = "through_pointer", .name_span = .{ .begin = e.span.begin, .end = e.span.end } };
        t.* = .{
            .decl = decl,
            .display = "a function pointer",
            .symbol = fmt.alloc_print(b.al(), $"{c.src().prefix}.$pointer{c.pointer_thunks.len()}.fn"),
            .unit = c.unit
        };
        const lowered = sig;
        forwards(b, t, sig, e.span, |ctx, args| => {
            const cv = mem.create(b.al(), hir.CallValue);
            const callee = mk_at(b, e.ty, e.span, .{ .cast = .{ .kind = .ptr_cast, .value = ctx } });
            cv.* = .{ .callee, .lowered, .closure = false, .args };
            return .{ .call_value = cv };
        });
        c.pointer_thunks.put(b.al(), sig, t);
    }
    const ctx = mk_at(
        b, b.tt().pointer(b.tt().u8_t(), true, false, false), e.span, .{ .cast = .{ .kind = .ptr_cast, .value = e } }
    );
    return mk_at(b, to, e.span, .{ .make_closure = .{ .func = t, .ctx } });
}

// fn_ 的参数是 (ctx, sig 的那几个)，体只有一句：把 body 给的（收 ctx 和那几个参数）返回出去
fn forwards(
    b: *Body, fn_: *hir.Function, sig: *Type, at: Span, body: Fn(*hir.Expr, []*hir.Expr) hir.ExprData
) void {
    const tt = b.tt();
    const ret = sig.data.function.ret;
    var params = List(*hir.Local).init(b.al());
    var ps = List(*Type).init(b.al());
    defer ps.deinit();
    const ctx = mem.create(b.al(), hir.Local);
    ctx.* = .{
        .name = "__ctx",
        .ty = tt.pointer(tt.u8_t(), true, false, false),
        .span = at,
        .is_param = true,
        .hidden = true
    };
    params.push(ctx);
    ps.push(ctx.ty);
    var args = List(*hir.Expr).init(b.al());
    for pt, i in sig.data.function.params, [0..) {
        const l = mem.create(b.al(), hir.Local);
        l.* = .{
            .name = fmt.alloc_print(b.al(), $"a{i}"),
            .ty = pt,
            .span = at,
            .is_param = true,
            .hidden = true,
            .param_index = ps.items.len as u32
        };
        params.push(l);
        ps.push(pt);
        args.push(mk_at(b, pt, at, .{ .local = l }));
    }
    fn_.ty = tt.function(ps.items, ret);
    fn_.nullable_context = true;
    fn_.params = params.to_owned_slice();
    const call_e = mk_at(b, ret, at, body(mk_at(b, ctx.ty, at, .{ .local = ctx }), args.to_owned_slice()));
    const blk = mem.create(b.al(), hir.Block);
    blk.* = .{ .span = at };
    const s = mem.create(b.al(), hir.Stmt);
    s.* = .{
        .span = at,
        .data = if (ret.data == .void_) .{ .expr = call_e } else .{ .return_ = .{ .value = call_e } }
    };
    blk.stmts.push(b.al(), s);
    fn_.body = blk;
    b.x.c.w.functions.push(b.x.c.w.a, fn_);
}

// 调一个值：Fn（上下文排在实参前面）或者 *fn（C 的函数指针）
pub fn callable(t: *const Type) bool {
    return t.data == .closure or (t.data == .pointer and t.data.pointer.elem.data == .function);
}

pub fn call_value(b: *Body, n: *ast.Node, callee: *hir.Expr, args: []*ast.Node) *hir.Expr {
    if (is_err(callee.ty)) {
        for x in args { skip_expr(b, x); } // 实参里用到的变量照样算用过
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    var sig: ?*Type = null;
    var closure = false;
    if (callee.ty.data == .closure) {
        sig = callee.ty.data.closure;
        closure = true;
    } else if (callee.ty.data == .pointer and callee.ty.data.pointer.elem.data == .function) {
        sig = callee.ty.data.pointer.elem;
    }
    const s = sig;
    if (s == null) {
        const field = n.data == .call and n.data.call.callee.data == .field;
        if (field and args.len == 0) { // xs.count()：是字段，去掉括号就对
            const f = &n.data.call.callee.data.field;
            rep(
                b, "S011", n.data.call.callee.span,
                $"'{f.name}' is a field ({tname(b, callee.ty)}), not a method: read it without the '()'"
            );
            b.x.c.fix("drop the '()'", b.at(.{ .begin = f.name_span.end, .end = n.span.end }), "");
            return callee;
        }
        // req.stream(200, …)：stream 是字段，方法叫 respond_stream
        const near = if (field) method_around(b, &n.data.call.callee.data.field) else "";
        const more = if (near.len == 0) "" else fmt.alloc_print(b.al(), $"; the method is '{near}'");
        b.x.c.err(
            "S011", callee.span,
            fmt.alloc_print(b.al(), $"this is {tname(b, callee.ty)}, not a function, so it can't be called{more}")
        );
        if (near.len != 0)
            b.x.c.guess(
                fmt.alloc_print(b.al(), $"write '{near}'"), b.at(n.data.call.callee.data.field.name_span), near
            );
        return error_expr(b, n.span);
    }
    const want = s.data.function;
    if (args.len != want.params.len and !(want.variadic and args.len > want.params.len)) {
        const plural = if (want.params.len == 1) "" else "s";
        const more = if (want.variadic) " or more" else "";
        rep(
            b, "S010", n.span,
            $"this {tname(b, callee.ty)} takes {want.params.len}{more} argument{plural}, got {args.len}"
        );
        return error_expr(b, n.span);
    }
    var out = List(*hir.Expr).init(b.al());
    for a, i in args, [0..) {
        out.push(if (i >= want.params.len) c_vararg(b, a)
            else expr(b, a, if (want.params[i] == tt.per_paste()) null else want.params[i]));
    }
    const lowered = if (closure) with_ctx(b, s) else s;
    const cv = mem.create(b.al(), hir.CallValue);
    cv.* = .{ .callee, .lowered, .closure, .args = out.to_owned_slice() };
    return mk(b, want.ret, n.span, .{ .call_value = cv });
}

// 插值字符串和参数类型随调用点变化的泛型回调需要在调用处特化。
const PastedBody = struct { name: []const u8, node: *ast.Node, sig: *Type, used: bool = false }; // used：fn 的体里调到过它（展开过）

pub const Paste = struct {
    func: *hir.Function,
    caller: *Body, // 调用处（块回到这里查）
    bodies: RawList(PastedBody) = .{},
    interps: RawList(InterpArg) = .{}, // fmt.Interp 参数拿到的插值字符串
    result: ?*hir.Local = null, // 结果（void / noreturn 的没有）
    exit: *hir.While, // fn 的 return：写结果、跳出
};

pub fn find_pasted(pf: *Paste, name: []const u8) ?*PastedBody {
    for *pb in pf.bodies.items {
        if (pb.name == name) {
            pb.used = true;
            return pb;
        }
    }
    return null;
}

fn generic_callback(b: *Body, t: *Type) bool {
    if (t.data != .closure) return false;
    for pt in t.data.closure.data.function.params { if (pt == b.tt().per_paste()) return true; }
    return false;
}

pub fn wants_paste(b: *Body, func: *hir.Function) bool {
    if (!func.comptime_only or func.ty == null or func.decl.body == null) return false;
    for p in func.ty.data.function.params { if (is_interp(p) or generic_callback(b, p)) return true; }
    return false;
}

// LSP：没有留下调用的 HIR 的调用（贴进来的、折成常量的），被调的名字在这里记（着色、跳转、找引用）
pub fn index_instance_call(b: *Body, c: ast.Call, func: *hir.Function) void {
    switch (c.callee.data) {
        .ident => code_index.index_fn_use(b.x.c, b.at(c.callee.span), func),
        .field => |fl| code_index.index_fn_use(b.x.c, b.at(fl.name_span), func),
        else => {},
    }
}

// 提前求出普通参数，只有插值和待特化的闭包需要保留语法树。
// pre 是泛型调用里已经查过的实参（按运行时的参数排，没有的是 null）
// 正贴着的一层层里已经有它了（a 里调 a，或者 a 里调 c、c 里调 a）：给中间经过了谁（" (through 'c')"），没有是 null。
// 按类型、按编译期的数往下走的（每层是另一个实例）停得下来，只拦贴得太深的
fn never_ends(b: *const Body, func: *const hir.Function) ?[]const u8 {
    var deep: usize = 0;
    var last: ?*const hir.Function = null;
    var at = b.paste;
    while (at) |p| : (at = p.caller.paste) {
        if (p.func == func and !takes_comptime(func.decl) or deep > 64)
            return if (last) |x| fmt.alloc_print(b.x.al(), $" (through '{x.display}')") else "";
        if (last == null and p.func != func) last = p.func;
        deep += 1;
    }
    return null;
}

fn takes_comptime(f: *const ast.FnDecl) bool {
    for p in f.params { if (compile_time_param(p)) return true; }
    return false;
}

pub fn paste_call(
    b: *Body, n: *ast.Node, func: *hir.Function, self_arg: ?*hir.Expr, c: ast.Call, pre: []const ?*hir.Expr
) *hir.Expr {
    const f = func.decl;
    b.x.c.w.borrow(f);
    index_instance_call(b, c, func); // 贴进来的没有调用的 HIR
    if (never_ends(b, func)) |through| {
        rep(
            b, "S019", n.span,
            $"it calls itself{through}, and what takes a fmt.Interp is written out where it's called, so that never ends: the part that repeats takes finished text, '[]const u8'"
        );
        return error_expr(b, n.span);
    }
    const sig = func.ty.!.data.function;
    const tt = b.tt();
    const self_n: usize = if (self_arg != null) 1 else 0;
    // 运行时的参数和它们的实参：编译期的参数也写在实参里（simd.each(8, xs, ys)），按位置对上、跳过它们；
    // self 的实参在 self_arg 中。
    var rparams = List(*ast.Param).init(b.al());
    defer rparams.deinit();
    var rargs = List(?*ast.Node).init(b.al());
    defer rargs.deinit();
    var rdecl = List(usize).init(b.al()); // 运行时参数在声明里是第几个（取默认值用）
    defer rdecl.deinit();
    for *p, k in f.params, [0..) {
        if (compile_time_param(p.*)) continue;
        rparams.push(p);
        rdecl.push(k);
        rargs.push(if (k < self_n) null else if (k - self_n < c.args.len) c.args[k - self_n] else null);
    }
    const total = self_n + c.args.len;
    var missing_ok = total <= f.params.len;
    for p in f.params[#min(total, f.params.len)..] { missing_ok = missing_ok and p.value != null; }
    if (!missing_ok) {
        if (format_call(b, n, func, c)) return error_expr(b, n.span);
        const empty = if (total == self_n and rparams.items.len == self_n + 1 and func.comptime_only)
            fmt.alloc_print(b.al(), $"; with nothing to say it's '{f.name}(\"\")'") else ""; // io.println()
        rep(
            b, "S010", n.span,
            $"'{types.brief(b.al(), func.display)}' takes {how_many(b, f.params, self_n)}, got {total - self_n}{param_names(b, func.decl.params, func.unit, self_n, c.args, n)}{empty}"
        );
        doc_note(b, func.decl, func.unit);
        if (empty.len != 0) fix(b, "print an empty line", .{ .begin = n.span.end - 1, .end = n.span.end - 1 }, "\"\"");
        memory_order_fix(b, n, func.decl.params[#min(self_n, func.decl.params.len)..], func.unit, c.args.len);
        _ = offer_lead(b, n, func, c.args, self_n);
        get_or(b, n, func, c.args, f.params.len - self_n);
        skip_args(b, c.args, if (sig.params.len == f.params.len) sig.params[self_n..] else &.{}); // 有编译期的参数时对不上位置
        return error_expr(b, n.span);
    }
    const errors_at_start = b.x.c.w.mark();
    const exit = new_while(b);
    exit.once = true;
    var pf = Paste{ .func, .caller = b, .exit };
    const blk = new_block(b, n.span);
    blk.inlined = func;
    blk.call_site = b.at(n.span);
    var binds = List(*hir.Local).init(b.al());
    defer binds.deinit();
    for pt, i in sig.params, [0..) {
        const arg = rargs.items[i];
        const p = rparams.items[i];
        if (is_interp(pt) and arg != null) { // fmt.Interp：插值字符串留着等 #write 展开（洞到时候回到这里查），别的要是一个字符串
            const a = arg;
            if (a.data == .istring) {
                pf.interps.push(b.al(), .{ .name = p.name, .parts = a.data.istring });
                continue;
            }
            if (a.data == .ident and b.paste != null) { // 外层 fn 的 Interp 原样转交下去：洞还在最初的调用处算
                if (find_interp(b.paste, a.data.ident)) |outer| {
                    pf.interps.push(b.al(), .{
                        .name = p.name,
                        .parts = outer.parts,
                        .value = outer.value,
                        .at = outer.at ?? b.paste.caller
                    });
                    continue;
                }
            }
            if (text_inside(a)) { // io.println(if (n == 1) $"{n} file" else "none")：走到哪支写哪支，当成只有一个洞的
                const one = mem.alloc(b.al(), ast.IStringPart, 1);
                one[0] = .{ .expr = a, .span = a.span };
                pf.interps.push(b.al(), .{ .name = p.name, .parts = one });
                continue;
            }
            var v = check(b, a, null);
            if (v.ty.data == .pointer and !v.ty.data.pointer.many and v.ty.data.pointer.elem.data == .array)
                v = coerce(b, v, tt.slice(v.ty.data.pointer.elem.data.array.elem, true)); // &buf
            if (is_err(v.ty)) return error_expr(b, n.span);
            if (is_interp(v.ty)) { // fn 自己的体按普通函数查的那一遍：它的 fmt.Interp 参数交下去，只查不展开
                pf.interps.push(b.al(), .{ .name = p.name });
                continue;
            }
            if (!types.is_string(v.ty)) {
                // io.println(n)：数、bool、枚举放进 $"…" 就是文本，带改法
                const writes = v.ty.named() != null and method_of(b.x.c.w, v.ty, "format") != null; // 自己说得出怎么写成文字的
                const plain = v.ty.is_numeric() or v.ty.data == .bool_ or v.ty.data == .enum_ or writes;
                if (plain) {
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: put the value in one, '$\"{{…}}\"'"
                    );
                    const at = b.at(a.span);
                    b.x.c.w.fix("wrap it in $\"{…}\"", &.{
                        .{ .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, .text = "$\"{" },
                        .{ .span = .{ .unit = at.unit, .begin = at.end, .end = at.end }, .text = "}\"" }
                    });
                } else if (v.ty.data == .error_union and types.is_string(v.ty.data.error_union.payload)) { // io.println(json.pretty(…))
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: it may be an error, so put 'try' in front (hands the error on) or handle it with 'catch'"
                    );
                    const at = b.at(a.span);
                    const ret = if (b.func) |own| (if (own.ty) |x| x.data.function.ret else null) else null;
                    const put: Span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin };
                    if (ret != null and ret.data == .error_union) b.x.c.fix("write 'try' in front", put, "try ") // 错误有处可交
                    else b.x.c.guess("write 'try' in front", put, "try ");
                } else if (v.ty.data == .array and types.is_string(tt.slice(v.ty.data.array.elem, true))) { // [40]u8
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: as text it's a slice of it, '{n_text(b, a.span)}[0..]'"
                    );
                    fix(b, "write '[0..]'", .{ .begin = a.span.end, .end = a.span.end }, "[0..]");
                } else if (text_items(b, v.ty)) { // io.println(out)，out 是 List(u8)
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: its text is '{n_text(b, a.span)}.items'"
                    );
                    fix(b, "write '.items'", .{ .begin = a.span.end, .end = a.span.end }, ".items");
                } else if (!is_err(v.ty)) {
                    rep(
                        b, "S002", a.span,
                        $"this takes a string or an interpolated string, found {tname(b, v.ty)}: what is in it is shown with ':?', '$\"{{{n_text(b, a.span)}:?}}\"'"
                    );
                    const at = b.at(a.span);
                    b.x.c.guess("show what is in it", at, fmt.alloc_print(b.al(), $"$\"{{{n_text(b, a.span)}:?}}\""));
                }
                return error_expr(b, n.span);
            }
            pf.interps.push(b.al(), .{ .name = p.name, .value = coerce(b, v, tt.slice(tt.u8_t(), true)) });
            continue;
        }
        if (generic_callback(b, pt)) {
            if (arg == null or arg.data != .lambda) {
                rep(b, "S026", n.span, $"'{p.name}' needs a lambda whose parameter types can be inferred at each call");
                return error_expr(b, n.span);
            }
            pf.bodies.push(b.al(), .{ .name = p.name, .node = arg, .sig = pt.data.closure });
            continue;
        }
        const given = if (i < pre.len) pre[i] else null;
        var v: *hir.Expr = undefined;
        if (i < self_n) {
            v = coerce(b, self_arg.!, pt);
        } else if (given != null) {
            v = coerce(b, given, pt);
        } else if (arg != null) {
            v = expr(b, arg, pt);
        } else { // 没给：默认值（#src() 是调用处）
            const d = call_default(b, func, i, rdecl.items[i], n.span);
            if (d == null) return error_expr(b, n.span); // 默认值报过错
            v = coerce(b, d, pt);
        }
        const l = mem.create(b.al(), hir.Local);
        // 参数的声明属于被展开的函数。实参表达式 v 保留调用方自己的源码位置。
        l.* = .{ .name = p.name, .ty = v.ty, .span = b.x.c.at_unit(func.unit, p.span), .pasted_param = true };
        const binding = var_stmt(b, p.span, l, v);
        binding.span = l.span;
        blk.stmts.push(b.al(), binding);
        binds.push(l);
    }
    const ret = sig.ret;
    if (ret.data != .void_ and ret.data != .noreturn and !is_err(ret)) {
        const r = hidden_local(b, "__inline", ret, n.span);
        r.is_mut = true;
        r.pasted_result = true;
        pf.result = r;
        blk.stmts.push(b.al(), var_stmt(b, n.span, r, null));
    }
    // fn 的体：在它所在的模块里、带着它的绑定查；作用域只有参数，没有循环
    var ib = Body{
        .x = .{
            .c = &b.x.c.w.mods[func.unit],
            .owner = func.owner,
            .env = func.env,
            .self_t = func.self_t,
            .iface = func.iface,
            .bounds = func.bounds
        },
        .func = b.func,
        .paste = &pf
    };
    ib.push_scope();
    for l in binds.items { ib.names.push(b.al(), .{ .name = l.name, .local = l }); }
    // 体的位置在 fn 自己的模块里（经 ib 换算：b 的是调用方的模块）——覆盖率的区域、调试信息记在它的文件里（位置带着文件）
    const fbody = f.body.!;
    const inner = new_block(&ib, fbody.span);
    push_stmts(&ib, inner, fbody.data.block.stmts);
    // !void 走到末尾：结果是没错
    const whole = hir.Stmt{ .span = ib.at(fbody.span), .data = .{ .block = inner } };
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_ and !terminates(&whole)) {
        inner.stmts.push(
            b.al(),
            st(b, n.span, .{ .assign = .{
                .lhs = local_ref(b, pf.result.!, n.span),
                .rhs = mk(b, ret, n.span, .{ .err_wrap_ok = null })
            } })
        );
    }
    exit.body = st(&ib, fbody.span, .{ .block = inner });
    blk.stmts.push(b.al(), st(b, n.span, .{ .while_ = exit }));
    // fn 自己的体里、贴到这里才出的错：报在调用处（它自己的体另外按普通函数查过）
    retarget(b, errors_at_start.diags, func, n.span);
    // 一次都没展开的回调（fn 的体在调到它之前就出错了：占位实例里猜的类型参数）：LSP 时照样试查 lambda 的体
    for pb in pf.bodies.items {
        if (!pb.used and pb.node.data == .lambda) _ = lambda_untyped(b, pb.node, pb.node.data.lambda);
    }
    const value = if (pf.result) |r| local_ref(b, r, n.span)
        else mk(b, if (is_err(ret)) tt.error_t else ret, n.span, .undef);
    return stmt_expr(b, value.ty, n.span, blk, value);
}

const pasted = " can't be pasted here: ";

// first 以后报在 fn 的声明里的改报在调用处，说法前面说明是贴的时候出的
fn retarget(b: *Body, first: usize, func: *hir.Function, at: ast.Span) void {
    const fb = func.decl.body ?? return;
    const w = b.x.c.w;
    const to = b.at(at);
    for *d in w.diags.items[first..] {
        if (d.span.unit != func.unit or d.span.begin < func.decl.name_span.begin or d.span.end > fb.span.end) continue;
        d.span = to;
        // 一层层贴进来的（alloc_print 里的 try_alloc_print）：只留最外面、写在自己代码里的那个名字
        const why = if (d.message.index_of(pasted)) |i| d.message[i + pasted.len ..] else d.message;
        d.message = fmt.alloc_print(w.a, $"'{func.display}'{pasted}{why}");
    }
}

// 每次调用分别定参数类型，再按普通闭包检查和调用。return 和循环 始终属于 lambda。
pub fn paste_body(b: *Body, n: *ast.Node, pf: *Paste, pb: *PastedBody, args: []*ast.Node) *hir.Expr {
    const sig = pb.sig.data.function;
    if (args.len != sig.params.len) {
        rep(b, "S010", n.span, $"this takes {sig.params.len} arguments, got {args.len}");
        skip_args(b, args, sig.params);
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    const values = mem.alloc(b.al(), *hir.Expr, args.len);
    const params = mem.alloc(b.al(), *Type, args.len);
    for a, i in args, [0..) {
        const want: ?*Type = if (sig.params[i] == tt.per_paste()) null else sig.params[i];
        const v = expr(b, a, want);
        if (v.ty.is_untyped()) {
            rep(b, "S026", a.span, $"a generic callback argument needs a type, e.g. '3 as i32'");
            return error_expr(b, n.span);
        }
        values[i] = v;
        params[i] = v.ty;
    }
    const concrete = tt.function(params, sig.ret);
    const callee = expr(pf.caller, pb.node, tt.closure(concrete));
    if (is_err(callee.ty)) return error_expr(b, n.span);
    const cv = mem.create(b.al(), hir.CallValue);
    cv.* = .{ .callee, .lowered = with_ctx(b, concrete), .closure = true, .args = values };
    return mk(b, sig.ret, n.span, .{ .call_value = cv });
}

// fn 的体里的 return：写结果、跳出贴进来的代码
pub fn paste_return(b: *Body, pf: *Paste, n: *ast.Node, value: ?*ast.Node) *hir.Stmt {
    const ret = pf.func.ty.!.data.function.ret;
    if (value) |v| if (return_in_branches(b, ret, v)) |s| return s;
    const blk = new_block(b, n.span);
    var v: ?*hir.Expr = null;
    if (value != null) {
        if (ret.data == .void_) {
            const e = expr(b, value, null); // return f();（f 也是 void）：先算它再跳出去，同普通的函数
            if (is_err(e.ty) or e.ty.data == .void_ or e.ty.data == .noreturn)
                blk.stmts.push(b.al(), st(b, value.span, .{ .expr = e }))
            else rep(b, "S002", value.span, $"'{pf.func.display}' returns void; remove the value");
        } else {
            v = expr(b, value, ret);
        }
    } else if (empty_return(b, ret, n.span)) |ok| {
        v = ok;
    } else if (ret.data != .void_ and !is_err(ret)) {
        rep(b, "S002", n.span, $"'{pf.func.display}' returns {tname(b, ret)}; 'return' needs a value");
    }
    if (v) |x| {
        if (pf.result) |r| {
            if (escaping_local(x)) |l| r.points_to = l; // fmt.buf_print(&buf, …) 给回来的一段
            lent.put(b, r, x);
            if (r.passing == null) stale.holds(b, r, x, r.depth); // fmt.alloc_print(scratch.allocator(), …)：是那个区的
            blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, r, n.span), .rhs = x } }));
        }
    }
    blk.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = pf.exit } }));
    return st(b, n.span, .{ .block = blk });
}
