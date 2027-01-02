//*
语句：块和里面的先后、分支、循环、return、defer，声明局部变量，赋值（哪里能改、改到的是不是一份拷贝），
走不走得到后面、分支的提示（#branch_hint）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer.{find_word, Tok, tok_text};
import .lent;
import .given_back;
import .dangling;
import .hir;
import .stale;
import .types;
import .regions;
import .code_index;

// 一串语句：走不到的（return / break / continue / unreachable 后面的）警告一次（S104），照样查。
// 编译期就知道条件的 if / switch 走到的那支走不下去（if (#type_kind(T) != .int) return 1;）时，后面的在这个实例 / 平台上不查也不生成
// （同 Zig；别的实例、平台上走得到，所以也不报 S104）：同不查的那支，里面用到的名字记成用过、给 LSP 试着查一遍
pub fn push_stmts(b: *Body, blk: *hir.Block, stmts: []*ast.Node) void {
    b.depth += 1;
    defer leave_block(b, blk);
    var dead = false;
    var broken = false; // 上一条里有错：条件认不出来的 while 看着像出不去，后面的别说走不到
    for s, k in stmts, [0..) {
        if (!dead and blk.stmts.items.len != 0 and diverges(blk.stmts.items[^1])) {
            const said = s.data == .unreachable_lit; // 自己写着走不到的，不用再说
            if (!broken and !said) warn(b, "S104", s.span, $"this code is never reached");
            dead = true;
        }
        const errors = b.x.c.w.errors;
        const h = stmt(b, s) ?? continue;
        broken = b.x.c.w.errors != errors;
        blk.stmts.push(b.al(), h);
        // 编译期展开的循环（for f in #fields(T) { if (…) return …; }）某一轮走掉了：也是只在这个实例上
        if (k + 1 < stmts.len and (!diverges(h) or s.data == .for_loop) and diverges_here(h)) {
            skip_stmts(b, stmts[k + 1 ..]);
            note_returned_released(b, stmts[0 .. k + 1]);
            return;
        }
    }
    note_returned_released(b, stmts); // 块里声明的变量还在作用域里
    note_released_twice(b, stmts);
}

// 带捕获的一支、循环的体：捕获是里层的变量，不带花括号的也一样（生成的代码里它们在自己的块里，出了块栈槽就交还）
pub fn open_capture(b: *Body) void {
    b.push_scope();
    b.depth += 1;
}

pub fn close_capture(b: *Body, blk: *hir.Block) void {
    leave_block(b, blk);
    b.pop_scope();
}

// 出了一层 { }：里面的局部变量、临时值的存储没了；外层还存着它们地址的变量记成悬空。
// 块里已经 return 了的，后面读不到；break / continue 走掉的，循环里声明的变量也到头了，只有循环外面的还读得到
fn leave_block(b: *Body, blk: *hir.Block) void {
    b.depth -= 1;
    stale.leave_block(b, blk);
    if (b.borrows.items.len == 0 and b.kept.items.len == 0) return;
    var most = b.depth;
    for s in blk.stmts.items {
        if (terminates(s)) {
            dangling.leave_block(b, most, true);
            b.borrows.items = b.borrows.items[0..keep_borrows(b)];
            return;
        }
        if (diverges(s) and b.loops.items.len != 0) most = #min(most, b.loops.items[^1].outside);
    }
    dangling.leave_block(b, most, false);
    var kept: usize = 0;
    for br in b.borrows.items {
        if (br.of.depth <= b.depth) {
            b.borrows.items[kept] = br;
            kept += 1;
        } else if (br.holder.depth <= most) { // 拿着地址的那个还在
            br.holder.stale = br.of;
            br.holder.stale_field = br.field;
            br.holder.stale_at = br.at;
            br.holder.stale_named = br.named;
        }
    }
    b.borrows.items = b.borrows.items[0..kept];
}

// 只留下指着的还在的那些，给出留了几条
fn keep_borrows(b: *Body) usize {
    var kept: usize = 0;
    for br in b.borrows.items {
        if (br.of.depth > b.depth) continue;
        b.borrows.items[kept] = br;
        kept += 1;
    }
    return kept;
}

// 赋值 lhs = rhs：rhs 是里层块的局部变量、&.{ … } 的临时值的地址，lhs 是外层 { } 声明的变量（或者它的字段）时记下，
// 出了那个块它就悬空（safety.md 第 2 节）。这个位置重新存了值，原来记的就不算了
fn note_borrow(b: *Body, lhs: *hir.Expr, rhs: *hir.Expr, at: ast.Span) void {
    // 切片的元素（xs[i]、for *r in xs 的 r.*）记在拿着切片的那个变量上；别的经指针到的地方不跟
    const holder = place_local(lhs) ?? held_by(lhs) ?? return;
    const field: i32 = if (lhs.data == .local) -1
        else if (lhs.data == .field and lhs.data.field.base.data == .local) lhs.data.field.index as i32
        else if (lhs.data is .index i and i.base.data is .field f and f.base.data == .local) f.index as i32 // list.items[i]
        else -2;
    var kept: usize = 0;
    for br in b.borrows.items {
        if (br.holder == holder and (field == -1 or br.field == field)) continue;
        b.borrows.items[kept] = br;
        kept += 1;
    }
    b.borrows.items = b.borrows.items[0..kept];
    if (holder.stale != null and (field == -1 or holder.stale_field == field)) holder.stale = null;
    if (b.paste != null or b.ct_block_depth > 0) return;
    const of = escaping_local(rhs) ?? return;
    if (of.is_param or of == holder or of.depth <= holder.depth) return;
    b.borrows.push(b.al(), .{
        .holder, .of, .field, .at = b.at(at), .named = if (of.hidden) inner_name(b, b.at(at), holder.depth) else null
    });
}

// 这段代码里写到的、声明得比第 depth 层深的变量（q = q.where(|e| => e.on >= d) 的 d）
fn inner_name(b: *Body, at: Span, depth: u32) ?*const hir.Local {
    const text = b.x.c.span_text(at);
    for x in b.names.items {
        if (x.local.hidden or x.local.depth <= depth or x.name.len == 0) continue;
        if (find_word(text, x.name, 0) != null) return x.local;
    }
    return null;
}

const temp_note = "('&.{ … }' with runtime values and '&T{ … }' live until the '}' of the block they are written in)";

/// 读到了 l，它里面还存着已经结束的块里的地址：报一次（同别的 S031，查完所有函数体才报，只在编译期跑的函数不报）
pub fn report_stale(b: *Body, l: *hir.Local, at: ast.Span) void {
    const of = l.stale ?? return;
    l.stale = null;
    const w = b.x.c.w;
    const func = b.func ?? return;
    if (b.paste != null or b.ct_block_depth > 0 or in_type_fn(b) or w.escapes_reported) return;
    const temp = of.hidden and (of.name == "__lit" or of.name == "__elems");
    const inner = if (temp) l.stale_named else null;
    const what = if (inner) |x| fmt.alloc_print(
        w.a, $"'{l.name}' still points into '{x.name}', a variable of a block that has ended"
    )
        else if (temp) fmt.alloc_print(
            w.a, $"'{l.name}' still points at a temporary of a block that has ended {temp_note}"
        )
        else if (of.hidden) fmt.alloc_print(
            w.a, $"'{l.name}' still holds a lambda whose context was on the stack of a block that has ended"
        )
        else fmt.alloc_print(w.a, $"'{l.name}' still points into '{of.name}', a variable of a block that has ended");
    w.escapes.push(w.a, .{
        .func,
        .key = "block",
        .at = b.at(at),
        .decl = l.stale_at,
        .message = fmt.alloc_print(
            w.a,
            $"{what}: its storage is gone; {if (inner) |x| fmt.alloc_print(w.a, $"declare '{x.name}'") else if (of.hidden and !temp) "declare what it captures" else "declare the value"} in the outer block, next to '{l.name}'{if (inner == null and of.hidden and !temp and b.loops.items.len == 0) " (one per turn when it was made in a loop), or pass it as an argument" else ""}"
        ),
        .name = l.name,
        .note = "the address was stored here"
    });
}

// 编译期就知道走不到、不查的代码（编译期的 if 没走的那支、走到的那支走不下去以后的语句、编译期的 switch 没走到的分支）：
// 里面用到的名字记成用过，给 LSP 试着查一遍（着色、跳转）
pub fn skip_node(b: *Body, n: *ast.Node) void {
    mark_used_in(b, n);
    shadow_check(b, n);
}

// 一串语句包成一个块一起（前面声明的后面用得到）
fn skip_stmts(b: *Body, stmts: []*ast.Node) void {
    const n = mem.create(b.al(), ast.Node);
    n.* = .{ .span = .{ .begin = stmts[0].span.begin, .end = stmts[^1].span.end }, .data = .{ .block = .{ .stmts } } };
    skip_node(b, n);
}

pub fn block(b: *Body, n: *ast.Node, stmts: []*ast.Node) *hir.Block {
    const blk = new_block(b, n.span);
    b.push_scope();
    push_stmts(b, blk, stmts);
    b.pop_scope();
    return blk;
}

// 分支体的第一句是 #branch_hint(.likely / .unlikely / .cold / .unpredictable)：认下这句（查体时不再报放错了地方），给出提示。
// 实参不对的在查那句时报（builtins.bsl），这里当没有
pub fn branch_hint(b: *Body, body: ?*ast.Node) hir.Hint {
    const n = body ?? return .none;
    if (n.data != .block or n.data.block.stmts.len == 0) return .none;
    const first = n.data.block.stmts[0];
    if (first.data != .builtin_call or !(first.data.builtin_call.name == "branch_hint")) return .none;
    b.branch_hints.push(b.al(), first);
    return hint_named(first.data.builtin_call.args);
}

pub fn hint_named(args: []*ast.Node) hir.Hint {
    if (args.len != 1 or args[0].data != .enum_lit) return .none;
    const s = args[0].data.enum_lit;
    if (s == "likely") return .likely;
    if (s == "unlikely") return .unlikely;
    if (s == "cold") return .cold;
    if (s == "unpredictable") return .unpredictable;
    return .none;
}

// cold 的一边走到的概率：同检查失败的分支（1 : 2^20 - 1，emit.bsl）；unlikely 是 llvm.expect 的 1 : 2000
const cold_odds: f64 = 1.0 - 1.0 / 1048576.0;

// 两边的提示换算到条件上：unpredictable 包成 #unpredictable（生成时跳转标 !unpredictable），别的是 llvm.expect（cold 带概率）
pub fn hinted(b: *Body, cond: *hir.Expr, then_hint: hir.Hint, else_hint: hir.Hint, at: ast.Span) *hir.Expr {
    if (then_hint == .none and else_hint == .none) return cond;
    const tt = b.tt();
    if (then_hint == .unpredictable or else_hint == .unpredictable)
        return intrinsic(b, tt.bool_t, at, .unpredictable, &.{cond});
    const up = then_hint == .likely or else_hint == .unlikely or else_hint == .cold; // 条件多半成立
    const down = then_hint == .unlikely or then_hint == .cold or else_hint == .likely;
    if (up and down) {
        rep(b, "S002", at, $"the branch hints of the two sides say opposite things");
        return cond;
    }
    const want = mk(b, tt.bool_t, at, .{ .bool_ = up });
    if (then_hint != .cold and else_hint != .cold) return intrinsic(b, tt.bool_t, at, .expect, &.{ cond, want });
    return intrinsic(b, tt.bool_t, at, .expect, &.{ cond, want, mk(b, tt.f64_t(), at, .{ .float = cold_odds }) });
}

// if / while 的体：块，或者一条语句（放进自己的作用域）
pub fn branch(b: *Body, n: *ast.Node) *hir.Stmt {
    if (n.data == .block) return st(b, n.span, .{ .block = block(b, n, n.data.block.stmts) });
    b.push_scope();
    const s = stmt(b, n);
    b.pop_scope();
    return s ?? st(b, n.span, .{ .block = new_block(b, n.span) });
}

pub fn stmt(b: *Body, n: *ast.Node) ?*hir.Stmt {
    if (b.masks.items.len > 0) { // #where 的块里：只收给向量的赋值、局部常量和套着的 #where
        const ok = n.data == .assign
            or n.data == .var_decl
            or (n.data == .builtin_call and n.data.builtin_call.name == "where");
        if (!ok) {
            rep(
                b, "S002", n.span,
                $"inside '#where' go assignments to vectors, local constants and another '#where' (every lane runs; control flow would leave some lanes behind)"
            );
            return null;
        }
    }
    switch (n.data) {
        .builtin_call => |bc| if (bc.name == branch_mark) return text_branch(b, bc.args[0]),
        else => {},
    }
    switch (n.data) {
        .var_decl => |v| return local_var(b, n, v),
        .assign => |a| return assign(b, n, a),
        .block => |blk| {
            const inside = block(b, n, blk.stmts);
            b.facts.append_slice(b.al(), b.left.items); // 走完它才到后面：里面知道的接着算数
            return st(b, n.span, .{ .block = inside });
        },
        .defer_stmt => |d| return defer_stmt(b, n, d),
        .if_expr => |i| {
            if (i.capture != null or i.else_capture != null) return if_capture(b, n, i);
            const then_hint = branch_hint(b, i.then); // 先认下两边的 #branch_hint（编译期就知道走哪支时也要：查那支时不报）
            const else_hint = branch_hint(b, i.otherwise);
            const pre = new_block(b, n.span);
            var bound: []Scoped = &.{};
            const errors = b.x.c.w.errors;
            const cond = named_condition(b, i.cond, pre, &bound);
            const known = b.known_choice(cond, errors);
            if (known != null and bound.len == 0) { // 条件编译期就知道（f.type == i32、常量）：只查走得到的那支；包在 if (true) 里，后面的语句不算走不到（S104），
                // 走到的那支走不下去时后面的不查（push_stmts）
                const yes = known;
                const other: ?*ast.Node = if (yes) i.otherwise else i.then;
                if (other != null) skip_node(b, other); // 不查的那支（别的平台的代码）里用到的不算没用过
                const taken: ?*ast.Node = if (yes) i.then else i.otherwise;
                const s = if (taken != null) branch(b, taken) else null;
                if (taken != null) b.facts.append_slice(b.al(), b.left.items);
                // 两支都写着离开（return if (comptime …) a else b）：换哪个平台都到不了后面，不用包。包了的话，外面
                // if (x == null) 里的这一句不算走不下去，x 后面还是可空的（2027-01-02）
                if (s != null and i.otherwise != null and leaves(i.then) and leaves(i.otherwise)) return s;
                const always = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true });
                return st(b, n.span, .{ .if_ = .{
                    .cond = always,
                    .then = s ?? st(b, n.span, .{ .block = new_block(b, n.span) }),
                    .otherwise = null
                } });
            }
            b.runtime_depth += 1; // 运行时才知道走哪支
            defer b.runtime_depth -= 1;
            const saved = b.facts.items.len;
            b.assume_choice(cond, true);
            const outside = b.names.items.len;
            b.names.append_slice(b.al(), bound);
            var mark = b.x.c.w.mark();
            const then = branch(b, i.then);
            note_unpruned(b, cond, false, mark);
            const yes = b.known_after(saved);
            b.names.items = b.names.items[0..outside];
            b.facts.items = b.facts.items[0..saved];
            b.assume_choice(cond, false);
            mark = b.x.c.w.mark();
            const otherwise: ?*hir.Stmt = if (i.otherwise) |o| branch(b, o) else null;
            note_unpruned(b, cond, true, mark);
            b.join_if(saved, then, yes, otherwise);
            const s = st(b, n.span, .{ .if_ = .{
                .cond = hinted(b, cond, then_hint, else_hint, i.cond.span),
                .then,
                .otherwise
            } });
            if (pre.stmts.items.len == 0) return s;
            pre.stmts.push(b.al(), s);
            return st(b, n.span, .{ .block = pre });
        },
        .while_loop => |w| {
            const k = enter_label(b, n, w.label);
            defer b.labels.items = b.labels.items[0..k];
            return while_loop(b, n, w);
        },
        .return_expr => |value| return return_stmt(b, n, value),
        .break_expr => |label| {
            label_use(b, n, label);
            const l = find_loop(b, label, n.span, true) ?? return null;
            l.used_break = true;
            return st(b, n.span, .{ .break_ = .{ .target = l.w } });
        },
        .continue_expr => |cn| {
            label_use(b, n, cn.label);
            const l = find_loop(b, cn.label, n.span, false) ?? return null;
            if (l.dispatch) |cur| { // continue :sw 值：带标签的 switch 再分派一次
                const v = cn.value;
                if (v == null) {
                    rep(
                        b, "S013", n.span,
                        $"'continue :{cn.label}' takes the value to switch on next: 'continue :{cn.label} .next'"
                    );
                    return null;
                }
                const blk = new_block(b, n.span);
                const to = expr(b, v, cur.ty);
                const known = hir.const_int(to);
                if (known == null) l.hops += 1;
                blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, cur, n.span), .rhs = to } }));
                blk.stmts.push(b.al(), st(b, n.span, .{ .continue_ = .{ .target = l.w, .to = known } }));
                return st(b, n.span, .{ .block = blk });
            }
            if (cn.value) |v| {
                rep(
                    b, "S002", v.span,
                    $"only a labeled switch takes a value with 'continue' ('sw: switch (x) {{ … continue :sw y; }}')"
                );
                return null;
            }
            if (l.iter) |it| { // 反射循环：跳出这一遍
                l.used_cont = true;
                return st(b, n.span, .{ .break_ = .{ .target = it } });
            }
            return st(b, n.span, .{ .continue_ = .{ .target = l.w } });
        },
        .unreachable_lit => return st(b, n.span, .unreachable_),
        .for_loop => |f| {
            const k = enter_label(b, n, f.label);
            defer b.labels.items = b.labels.items[0..k];
            return for_loop(b, n, f);
        },
        .switch_expr => |sw| {
            const k = enter_label(b, n, sw.label);
            defer b.labels.items = b.labels.items[0..k];
            const s = switch_lower(b, n, sw, null, .{});
            b.facts.append_slice(b.al(), b.left.items); // 每一支都知道的（switch_lower 合好了留在它自己的作用域里）
            return s;
        },
        .comptime_expr => |value| {
            if (value.data == .block) {
                if (at_compile_time(b))
                    return st(b, n.span, .{ .block = block(b, value, value.data.block.stmts) }); // 已经在编译期跑了
                return comptime_block(b, value, n.span);
            }
            return expr_stmt(b, check(b, n, null), n.span); // comptime f(…);
        },
        .unsupported => |what| {
            b.x.c.unsupported(b.at(n.span), what);
            return null;
        },
        .error_node => return null,
        else => {
            if (n.data is .binary x and x.op == .lt)
                if (b.x.c.span_text(b.at(.{ .begin = x.op_span.begin, .end = x.op_span.begin + 2 })) == "<-") { // Go 的 ch <- v
                    rep(
                        b, "S002", n.span,
                        "a value is sent to a channel with 'try ch.send(v)' (and taken with 'ch.recv()')"
                    );
                    return st(b, n.span, .{ .expr = error_expr(b, n.span) });
                };
            return expr_stmt(b, check(b, n, null), n.span);
        },
    }
}

pub fn new_while(b: *Body) *hir.While {
    const w = mem.create(b.al(), hir.While);
    w.* = .{};
    return w;
}

fn find_loop(b: *Body, label: []const u8, span: ast.Span, is_break: bool) ?*Loop {
    const word = if (is_break) "break" else "continue";
    var i = b.loops.items.len;
    while (i > b.loop_floor) {
        i -= 1;
        const l = &b.loops.items[i];
        if (label.len == 0 and l.dispatch != null) continue; // 不带标签的只认循环
        if (label.len != 0 and l.label != label) continue;
        return l;
    }
    // 序列错了的循环只按占位的类型试查体，没登记在 loops 里：写着的标签不是“没有”
    const written = b.x.c.w.shadowing != 0 and b.labels.items.any(|d| => d.name == label);
    if (label.len == 0) rep(b, "S013", span, $"'{word}' outside a loop")
    else if (!written) rep(b, "S013", span, $"unknown label '{label}'");
    return null;
}

// 步进语句：在体后面跑，先查它
fn step(b: *Body, c: *ast.Node) ?*hir.Stmt {
    b.stepping = true;
    defer b.stepping = false;
    return stmt(b, c);
}

fn while_loop(b: *Body, n: *ast.Node, w: *ast.While) ?*hir.Stmt {
    b.forget_assigned(n); // 下一轮回到开头时可能已经赋过
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const s = new_while(b);
    loop_attrs(b, s, w.attrs, n.span);
    const named = w.capture == null and names_in(w.cond);
    if (w.capture != null or named) {
        // while (opt) |v| body：每一轮先算一次 opt，没有值就停
        b.loops.push(b.al(), .{ .label = w.label, .w = s, .outside = b.depth, .from = n.span.begin });
        const body = new_block(b, w.body.span);
        var payload: ?*hir.Expr = null;
        var bound: []Scoped = &.{};
        const subject: ?*hir.Expr = if (w.capture) |cap| (if (w.cond.data == .binary
            and w.cond.data.binary.op == .kw_is) is_binding(b, w.cond, cap, body, &payload)
            else capture_subject(b, check(b, w.cond, null), w.cond, cap, body, &payload))
            else named_condition(b, w.cond, body, &bound);
        if (subject != null) {
            const no = mk(b, b.tt().bool_t, n.span, .{ .unary = .{ .op = .not, .operand = subject } });
            body.stmts.push(
                b.al(),
                st(b, n.span, .{ .if_ = .{
                    .cond = no,
                    .then = st(b, n.span, .{ .break_ = .{ .target = s } }),
                    .otherwise = null
                } })
            );
        } else { // 条件报过错：不知道停不停得下来，当会停（不然后面的都成了“走不到”）
            body.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = s } }));
        }
        const inner = new_block(b, w.body.span);
        open_capture(b);
        if (w.capture) |cap| bind_capture(b, cap, payload, inner);
        b.names.append_slice(b.al(), bound);
        if (w.cont) |c| s.cont = step(b, c);
        if (w.body.data == .block) {
            push_stmts(b, inner, w.body.data.block.stmts);
        } else if (stmt(b, w.body)) |x| {
            inner.stmts.push(b.al(), x);
        }
        close_capture(b, inner);
        body.stmts.push(b.al(), st(b, w.body.span, .{ .block = inner }));
        s.body = st(b, w.body.span, .{ .block = body });
        _ = stale.close_loop(b);
        return st(b, n.span, .{ .while_ = s });
    }
    var cond = expr(b, w.cond, b.tt().bool_t);
    if (cond.data == .bool_ and cond.data.bool_) {
        s.cond = null; // while (true)：一直转
    } else {
        s.cond = cond;
    }
    b.loops.push(b.al(), .{ .label = w.label, .w = s, .outside = b.depth, .from = n.span.begin });
    if (w.cont) |c| {
        b.push_scope();
        s.cont = step(b, c);
        b.pop_scope();
    }
    // 条件每一轮都重新判：体里到给它赋值之前都算判过（赋值处 forget_assigned 让它失效）；
    // 步进语句在体后面跑、体里可能已经赋过，所以它不算
    b.push_scope();
    b.assume_choice(cond, true);
    if (w.body.data == .block) s.body = branch(b, w.body) else {
        // 不带花括号的也是自己一层：这一轮的临时值（&.{ … }）到这一轮结束，下一轮盖在同一处
        const blk = new_block(b, w.body.span);
        open_capture(b);
        if (stmt(b, w.body)) |x| blk.stmts.push(b.al(), x);
        close_capture(b, blk);
        s.body = st(b, w.body.span, .{ .block = blk });
    }
    b.pop_scope();
    const only_when_false = !b.loops.items[^1].used_break;
    _ = stale.close_loop(b);
    if (only_when_false) { // while (p == null) { p = next(); } 以后 p 不是空的
        const from = b.facts.items.len;
        b.left.clear();
        b.assume_choice(cond, false);
        b.keep_common(from, &.{b.known_after(from)});
    }
    return st(b, n.span, .{ .while_ = s });
}

// return; 明确选择 void。null 即使同样没有载荷，也必须写 return null。
pub fn empty_return(b: *Body, ret: *Type, at: ast.Span) ?*hir.Expr {
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_)
        return mk(b, ret, at, .{ .err_wrap_ok = null });
    if (ret.data == .union_ and ret.data.union_.choice) {
        if (ret.data.union_.variant_index("void")) |i|
            return mk(b, ret, at, .{ .union_init = .{ .variant = i as u32, .payload = null } });
    }
    return null;
}

// defer 语句 / errdefer 语句：体登记到现在的作用域，离开时倒着做。体里不能 return、yield，break / continue 只能对体里自己的循环
fn defer_stmt(b: *Body, n: *ast.Node, d: ast.Defer) ?*hir.Stmt {
    if (d.on_error and b.func != null and !can_fail(b.func.ty.!.data.function.ret))
        rep(b, "S002", n.span, $"'errdefer' only runs when the function returns an error, and this one can't");
    if (d.on_error and b.paste != null)
        rep(b, "S013", n.span, $"'errdefer' isn't possible inside a specialized function's pasted body");
    const floor = b.loop_floor;
    b.loop_floor = b.loops.items.len;
    b.defer_depth += 1;
    if (d.on_error) b.runtime_depth += 1; // 做不做运行时才知道
    if (!d.on_error) b.plain_defer_depth += 1;
    const keys_at = b.defer_keys.items.len;
    const failure: ?*hir.Local = if (d.capture != null) hidden_local(b, "__failure", b.tt().any_error(), n.span)
        else null;
    var body: *hir.Stmt = undefined;
    if (failure) |l| {
        l.long = true;
        l.is_mut = true;
        open_capture(b);
        const inner = new_block(b, d.body.span);
        bind_capture(b, d.capture.!, local_ref(b, l, d.capture.!.span), inner);
        inner.stmts.push(b.al(), branch(b, d.body));
        close_capture(b, inner);
        body = st(b, d.body.span, .{ .block = inner });
    } else body = branch(b, d.body);
    if (!d.on_error) {
        b.plain_defer_depth -= 1;
        // 体里恢复的地方登记到现在的作用域：离开它以前暂存的局部地址都会被换掉
        for k in b.defer_keys.items[keys_at..] { b.restores.push(b.al(), k); }
        b.defer_keys.items = b.defer_keys.items[0..keys_at];
        given_back.note(b, body, n.span);
    }
    if (d.on_error) b.runtime_depth -= 1;
    b.defer_depth -= 1;
    b.loop_floor = floor;
    b.live_defers += 1;
    if (d.on_error) b.live_errdefers += 1;
    if (failure) |l| b.failures.push(b.al(), l);
    return st(b, n.span, .{ .scope_exit = .{ .action = body, .on_error = d.on_error, .failure } });
}

fn can_fail(ret: *Type) bool {
    return ret.data == .error_union or is_err(ret);
}

// 函数以外的 return（全局常量的初值里 `f() catch { return; }`，编辑器里敲到一半常见）：报错，值照样查（LSP 的索引），不生成语句
fn return_outside(b: *Body, n: *ast.Node, value: ?*ast.Node) ?*hir.Stmt {
    rep(b, "S013", n.span, $"'return' is only allowed inside a function");
    if (value) |v| _ = expr(b, v, null);
    return null;
}

/// 试查 lambda 的语句块时碰到的 return（generic_calls.bsl 的 lambda_body_type）
pub const Returns = struct {
    first: ?*Type = null,
    null_: bool = false,
    loose: bool = false, // 有一个 return 给的是没有类型的字面量（return 0）
    fails: bool = false, // 有 try、return error.名字：结果是 !T
    ends: bool = false // 体的末尾走不到：每条路都返回了
};

fn note_return(b: *Body, r: *Returns, value: ?*ast.Node) void {
    const v = value ?? { r.first = r.first ?? b.tt().void_t; return; };
    if (v.data == .null_lit) { r.null_ = true; return; }
    if (v.data == .error_lit) { r.fails = true; return; }
    const t = check(b, v, r.first).ty; // 后面的字面量照第一个的类型落
    if (t.data == .error_set) { r.fails = true; return; } // catch |e| return e
    if (is_err(t) or t.data == .noreturn) return;
    if (t.is_untyped() or t.data == .enum_literal) { r.loose = true; return; }
    const old = r.first ?? { r.first = t; return; };
    if (peer_type(b, old, t)) |both| r.first = both;
}

fn return_stmt(b: *Body, n: *ast.Node, value: ?*ast.Node) ?*hir.Stmt {
    if (b.defer_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a 'defer' block");
    if (b.ct_block_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a 'comptime {{ … }}' block");
    if (b.paste) |pf| return paste_return(b, pf, n, value); // fn 里的 return：跳出贴进来的代码
    const func = b.func ?? return return_outside(b, n, value);
    if (b.returns) |r| {
        if (value) |v| if (picks(v, .error_lit) or picks(v, .block)) return stmt(b, returns_inside(b, v, true));
        note_return(b, r, value);
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    const ret = func.ty.!.data.function.ret;
    const v = value;
    if (v == null) {
        if (empty_return(b, ret, n.span)) |ok| return st(b, n.span, .{ .return_ = .{ .value = ok } });
        if (ret.data != .void_ and !is_err(ret))
            rep(b, "S002", n.span, $"'{func.display}' returns {tname(b, ret)}; 'return' needs a value");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (is_err(ret) and branches_literal(v)) { // 返回类型没认出来（报过了）：两支字面量落不到哪去，不跟着报
        skip_expr(b, v);
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (return_in_branches(b, ret, v)) |s| return s;
    if (ret.data == .void_) { // return f();（f 也是 void，同 Zig、C++）：先算它再返回
        const e = expr(b, v, null);
        if (!is_err(e.ty) and e.ty.data != .void_ and e.ty.data != .noreturn) {
            const main = func.display == "main"; // C 的 return 0;
            rep(
                b, "S002", v.span,
                $"'{func.display}' returns void; remove the value{if (main) " (to give an exit code: 'pub fn main() u8')" else ""}"
            );
            // 猜的改法：把值去掉（值里有调用的，要不要留成单独一句由人看）
            const after = n.span.begin + 6;
            if (v.span.begin >= after and b.x.c.span_text(b.at(.{ .begin = n.span.begin, .end = after })) == "return")
                if (main and n_text(b, v.span) == "0") b.x.c.fix(
                    "remove the value",
                    b.at(.{ .begin = after, .end = v.span.end }),
                    ""
                )
                else b.x.c.guess("remove the value", b.at(.{ .begin = after, .end = v.span.end }), "");
            return st(b, n.span, .{ .return_ = .{ .value = null } });
        }
        const blk = new_block(b, n.span);
        blk.stmts.push(b.al(), st(b, v.span, .{ .expr = e }));
        blk.stmts.push(b.al(), st(b, n.span, .{ .return_ = .{ .value = null } }));
        return st(b, n.span, .{ .block = blk });
    }
    if (v.data == .null_lit and ret.data == .error_union and ret.data.error_union.payload.data == .void_) { // Go 的 return nil
        rep(b, "S002", v.span, $"'{func.display}' gives nothing back when it works: write 'return;'");
        fix(b, "write 'return;'", .{ .begin = n.span.begin, .end = v.span.end }, "return");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (v.data == .builtin_call and v.data.builtin_call.name == "tail")
        return tail_return(b, n, v, v.data.builtin_call);
    return make_return(b, n.span, expr(b, v, ret));
}

/// return switch (code) { 1 => error.a, 2 => {}, else => f() }：换成每一支自己 return。直接写着错误的换——错误是在那一支里新出的，
/// 来路从那一行记起，附着的话（bs_error_about）跟着换；合成一个值再返回就看不出是新的还是转交的（2026-12-28：驱动里这样写的，
/// 说明停在上一次）。返回 void（!void）的有一支是 { … } 也换：做完它就返回
pub fn return_in_branches(b: *Body, ret: *Type, v: *const ast.Node) ?*hir.Stmt {
    const nothing = ret.data == .void_ or ret.data == .error_union and ret.data.error_union.payload.data == .void_;
    if (!(ret.data == .error_union and picks(v, .error_lit) or nothing and picks(v, .block))) return null;
    return stmt(b, returns_inside(b, v, nothing));
}

// v 是 if / switch，有一支直接就是 what 那种写法
pub fn picks(v: *const ast.Node, what: enum { error_lit, block }) bool {
    const is = |x: *const ast.Node| => switch (what) {
        .error_lit => x.data == .error_lit, .block => x.data == .block
    } or picks(x, what);
    switch (v.data) {
        .if_expr => |i| return i.otherwise != null and (is(i.then) or is(i.otherwise)),
        .switch_expr => |s| {
            for p in s.prongs { if (p.body) |x| if (is(x)) return true; }
            return false;
        },
        else => return false,
    }
}

// 每一支换成 return 它。{ … } 的：nothing 时后面接一个 return，不然照旧当值查（自己没有 return 出去的报“这一支没给值”）
fn returns_inside(b: *Body, v: *const ast.Node, nothing: bool) *ast.Node {
    const al = b.al();
    const back = |x: *ast.Node| => {
        const r = mem.create(al, ast.Node);
        r.* = .{ .span = x.span, .data = .{ .return_expr = if (nothing and x.data == .block) null else x } };
        if (x.data == .return_expr or nothing and x.data == .block and leaves(x)) return x;
        if (x.data != .block or !nothing) return r;
        const whole = mem.create(al, ast.Node);
        whole.* = x.*;
        whole.data.block.stmts = [_][]const *ast.Node{ x.data.block.stmts, &.{r} }.concat(al);
        return whole;
    };
    const n = mem.create(al, ast.Node);
    n.* = v.*;
    switch (v.data) {
        .if_expr => |i| {
            n.data.if_expr.then = back(i.then);
            n.data.if_expr.otherwise = back(i.otherwise.!);
        },
        .switch_expr => |s| {
            const prongs = mem.dupe(al, ast.Prong, s.prongs);
            for *p in prongs { if (p.body) |x| p.body = back(x); }
            n.data.switch_expr.prongs = prongs;
        },
        else => {},
    }
    return n;
}

// return #tail f(x)：一定是尾调用（LLVM 的 musttail）：被调的收一样的参数、返回一样的类型；
// 放在内存里传的、经 Fn 调的、C 函数不行
fn tail_return(b: *Body, n: *ast.Node, bn: *ast.Node, bc: ast.BuiltinCall) *hir.Stmt {
    const span = n.span;
    if (bc.args.len != 1 or bc.args[0].data != .call) {
        rep(b, "S010", bn.span, $"'#tail' takes a call: 'return #tail f(x);'");
        return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
    }
    const func = b.func.!;
    if (b.live_defers > 0) return tail_fail(b, bn, span, "can't bypass a 'defer'; use an ordinary return");
    for loop in b.loops.items {
        if (loop.owns_iterator) return tail_fail(b, bn, span, "can't bypass iterator cleanup; use an ordinary return");
    }
    const me_t = func.ty.!;
    const me = me_t.data.function;
    const e = check(b, bc.args[0], me.ret);
    if (is_err(e.ty)) return st(b, span, .{ .return_ = .{ .value = e } });
    const is_call = e.data == .call;
    const is_cv = e.data == .call_value;
    if (is_cv and e.data.call_value.closure)
        return tail_fail(
            b, bn, span,
            "can't go through an 'Fn' value: calling it passes its context first, so it never matches this function's parameters (use a '*fn', e.g. a dispatch table of '*fn')"
        );
    if ((!is_call and !is_cv) or (is_call and e.data.call.callee.is_extern))
        return tail_fail(
            b, bn, span, "calls a basalt function directly or through a '*fn' (not a C function or an interface method)"
        );
    // powerpc64le（ELFv2）：只有共用一个 TOC 的直接调用（同一个模块里的函数）变得成跳转——经 *fn 的、别的模块里的，调完要恢复调用方的 TOC（r2），
    // LLVM 做不了 musttail 会在生成时整个崩掉；在这里就报（2026-12-14）
    if (!b.x.c.w.opts.target.musttail()) {
        rep(
            b, "S033", bn.span,
            $"'#tail' isn't possible on {b.x.c.w.opts.target.arch_name()}: LLVM doesn't do guaranteed tail calls there"
        );
        return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
    }
    if (b.x.c.w.opts.target.arch == .powerpc64le) {
        const why: ?[]const u8 = if (is_cv and !b.x.c.w.opts.target.indirect_musttail()) "through a '*fn'"
            else if (is_call
                and hir.emit_unit(e.data.call.callee) != hir.emit_unit(func)) "to a function in another module"
            else null;
        if (why != null) {
            rep(
                b, "S033", bn.span,
                $"'#tail' {why} isn't possible on powerpc64le: the caller has to restore its TOC (r2) after such a call, so it can't become a jump"
            );
            return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
        }
    }
    const it_t = if (is_call) e.data.call.callee.ty.! else e.data.call_value.lowered;
    const it = it_t.data.function;
    var same = it.ret == me.ret and it.params.len == me.params.len;
    if (same) {
        for p, i in me.params, [0..) { same = same and it.params[i] == p; }
    }
    if (!same)
        return tail_fail(
            b, bn, span,
            fmt.alloc_print(
                b.al(),
                $"needs the callee to take and return the same types as '{func.display}' ({tname(b, me_t)}), found {tname(b, it_t)}"
            )
        );
    for p in me.params {
        if (in_memory(p))
            return tail_fail(
                b, bn, span,
                fmt.alloc_print(
                    b.al(), $"can't pass {tname(b, p)}: it goes by address into the caller's frame; pass a pointer"
                )
            );
    }
    if (in_memory(me.ret))
        return tail_fail(
            b, bn, span,
            fmt.alloc_print(b.al(), $"can't return {tname(b, me.ret)}: it goes through the caller's memory")
        );
    if (is_cv) { // 经 *fn：C 的约定，只认两边传法一样的标量
        for p in me.params {
            if (!c_plain(p))
                return tail_fail(
                    b, bn, span,
                    fmt.alloc_print(
                        b.al(),
                        $"through a '*fn' can only pass scalars that C passes the same way (32- or 64-bit integers, floats, pointers, enums over those), found {tname(b, p)}"
                    )
                );
        }
        if (!c_plain(me.ret))
            return tail_fail(
                b, bn, span,
                fmt.alloc_print(
                    b.al(),
                    $"through a '*fn' can only return a scalar that C returns the same way, found {tname(b, me.ret)}"
                )
            );
    }
    if (b.paste != null) return tail_fail(b, bn, span, "doesn't apply inside a specialized function's pasted body");
    if (is_cv) e.data.call_value.tail = true else e.data.call.tail = true;
    return st(b, span, .{ .return_ = .{ .value = e } });
}

fn tail_fail(b: *Body, bn: *ast.Node, span: ast.Span, why: []const u8) *hir.Stmt {
    rep(b, "S011", bn.span, $"'#tail' {why}");
    return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
}

// 放在内存里传的：结构体（packed struct 是整数）、数组、联合、里面不是标量的 ?T / !T
fn in_memory(t: *Type) bool {
    return switch (t.data) {
        .struct_ => |s| s.backing == null,
        .array, .union_ => true,
        .optional => |e| e.data != .pointer and (e.data == .struct_ or e.data == .array or e.data == .union_),
        .error_union => |u| u.payload.data == .struct_ or u.payload.data == .array or u.payload.data == .union_,
        else => false,
    };
}

// C 和 basalt 传法一样的标量
fn c_plain(t0: *Type) bool {
    var t = t0;
    if (t.data == .void_ or t.is_float() or t.data == .pointer) return true;
    if (t.data == .optional) return t.data.optional.data == .pointer;
    if (t.data == .enum_) t = t.data.enum_.tag.!;
    return t.is_int() and (t.data.int.bits == 32 or t.data.int.bits == 64);
}

// 交出去的错误是现造的（常量、函数算出来的：return os_error(code)）开启新路径，是存着的（catch |err| 的 err、变量）接着记。
// 错误处理分支中的重新映射沿用被处理错误的来源（make_return 看 catch_depth）。
fn trace_origin(v: *hir.Expr) ?bool {
    if (v.data == .err_wrap_err) {
        var code = v.data.err_wrap_err;
        while (code.data == .cast) code = code.data.cast.value;
        return switch (code.data) {
            .local, .global, .field, .index, .deref, .payload, .err_value, .err_code => false,
            else => true,
        };
    }
    return null;
}

// v 是 !noreturn 的调用换成这里的 !T（coerce）：给那个调用
fn only_failure(v: *hir.Expr) ?*hir.Expr {
    if (v.data != .err_wrap_err or v.data.err_wrap_err.data != .err_code) return null;
    const from = v.data.err_wrap_err.data.err_code;
    const u = from.ty.data;
    return if (u == .error_union and u.error_union.payload.data == .noreturn) from else null;
}

// 出错返回以前：错误写给现在作用域里的 errdefer |e|
fn note_failure(b: *Body, blk: *hir.Block, span: ast.Span, code: *hir.Expr) void {
    for l in b.failures.items {
        blk.stmts.push(b.al(), st(b, span, .{ .assign = .{ .lhs = local_ref(b, l, span), .rhs = code } }));
    }
}

pub fn make_return(b: *Body, span: ast.Span, v: *hir.Expr) *hir.Stmt {
    check_escape(b, v, span, null);
    if (b.paste == null) { lent.returns(b, v); given_back.returned(b, v, span); }
    dangling.returned(b, v);
    if (only_failure(v)) |call| { // return self.fail(…)：先调（它自己记它的），再接上这一行
        const blk = new_block(b, span);
        if (gives_error(call)) blk.stmts.push(b.al(), st(b, span, .{ .err_trace = starts(b) }));
        const saved = hidden_local(b, "__returned", call.ty, span);
        blk.stmts.push(b.al(), var_stmt(b, span, saved, call));
        blk.stmts.push(b.al(), st(b, span, .{ .err_trace = .along }));
        const code = mk(b, b.tt().any_error(), span, .{ .err_code = local_ref(b, saved, span) });
        const back = mk(b, v.ty, span, .{ .err_wrap_err = code });
        note_failure(b, blk, span, code);
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = back, .errors = .yes } }));
        return st(b, span, .{ .block = blk });
    }
    if (trace_origin(v)) |begin| {
        const blk = new_block(b, span);
        blk.stmts.push(b.al(), st(b, span, .{ .err_trace = if (begin) starts(b) else .along }));
        var back = v;
        if (b.failures.items.len != 0) { // 错误只算一次
            const code = hidden_local(b, "__returned", b.tt().any_error(), span);
            blk.stmts.push(b.al(), var_stmt(b, span, code, v.data.err_wrap_err));
            note_failure(b, blk, span, local_ref(b, code, span));
            back = mk(b, v.ty, span, .{ .err_wrap_err = local_ref(b, code, span) });
        }
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = back, .errors = .yes } }));
        return st(b, span, .{ .block = blk });
    }
    // 直接转交调用或已保存的结果时，先求值，再检查实际标签。成功和 null 都不记录。
    const forwards = v.data != .err_wrap_ok and v.data != .undef and v.ty.data == .error_union;
    if (forwards) {
        const blk = new_block(b, span);
        const saved = hidden_local(b, "__returned", v.ty, span);
        blk.stmts.push(b.al(), var_stmt(b, span, saved, v));
        const ref = local_ref(b, saved, span);
        const failed = failure_test(b, ref);
        const append = st(b, span, .{ .err_trace = .along });
        blk.stmts.push(b.al(), st(b, span, .{ .if_ = .{ .cond = failed, .then = append, .otherwise = null } }));
        if (b.failures.items.len != 0) {
            const put = new_block(b, span);
            note_failure(b, put, span, mk(b, b.tt().any_error(), span, .{ .err_code = ref }));
            blk.stmts.push(
                b.al(),
                st(b, span, .{ .if_ = .{
                    .cond = failure_test(b, ref),
                    .then = st(b, span, .{ .block = put }),
                    .otherwise = null
                } })
            );
        }
        const errors: hir.ErrExit = if (b.live_defers > 0) .{ .when = failure_test(b, ref) } else .no;
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = ref, .errors } }));
        return st(b, span, .{ .block = blk });
    }
    return st(b, span, .{ .return_ = .{ .value = v } });
}

// 函数体最后一句是 switch 或者带 else 的 if、每一支都只是一个值（不是块、赋值、跳走）：它在哪；不是的给 null
pub fn tail_choice(func: *hir.Function) ?ast.Span {
    const body = func.decl.body ?? return null;
    const sig = func.ty ?? return null;
    if (sig.data.function.ret.data in .{ .void_, .noreturn }) return null;
    if (body.data != .block or body.data.block.stmts.len == 0) return null;
    const last = body.data.block.stmts[^1];
    const plain: Fn(?*ast.Node) bool = |x| => x != null
        and x.data not in .{ .block, .assign, .return_expr, .switch_expr, .if_expr };
    switch (last.data) {
        .switch_expr => |s| { for pr in s.prongs { if (!plain(pr.body)) return null; } },
        .if_expr => |i| { if (!plain(i.then) or !plain(i.otherwise)) return null; },
        else => return null
    }
    return last.span;
}

// 这个没用到的值是最后那句 switch 的一支：到末尾时一起说（要写 return），不一支支报
fn in_tail_choice(b: *Body, span: ast.Span) bool {
    const func = b.func ?? return false;
    const last = tail_choice(func) ?? return false;
    return last.begin <= span.begin and span.end <= last.end;
}

// 函数体最后一句是个没用到的值、类型和返回类型对得上（别的语言里最后一个值就是返回值）：说要写 return，带改法
fn tail_value(b: *Body, e: *hir.Expr, span: ast.Span) bool {
    const func = b.func ?? return false;
    const body = func.decl.body ?? return false;
    const sig = func.ty ?? return false;
    const ret = sig.data.function.ret;
    if (ret.data == .void_ or ret.data == .noreturn or is_err(ret)) return false;
    const inner = switch (ret.data) {
        .error_union => |u| u.payload,
        .optional => |o| o,
        else => ret,
    };
    if (e.ty != ret and e.ty != inner and !e.ty.is_untyped()) return false;
    if (body.data != .block or body.data.block.stmts.len == 0) return false;
    if (body.data.block.stmts[^1].span.begin != span.begin) return false;
    rep(
        b, "S014", span,
        $"'{func.decl.name}' returns {tname(b, ret)}: the result is given with 'return' (a value on the last line isn't returned on its own)"
    );
    fix(b, "write 'return'", .{ .begin = span.begin, .end = span.begin }, "return ");
    b.tail_said = true;
    return true;
}

// 有自己解锁的那种写法时带上：lock_raw()
fn by_hand(b: *Body, callee: *const hir.Function) []const u8 {
    const raw = fmt.alloc_print(b.al(), $"{callee.decl.name}_raw");
    if (method_of(b.x.c.w, callee.owner ?? return "", raw) == null) return "";
    return fmt.alloc_print(b.al(), $" (unlocking it yourself goes with '{raw}()')");
}

// m.lock(); … m.unlock();（别的语言的写法）：不要守卫、自己解锁的是 lock_raw
fn by_hand_fix(b: *Body, callee: *const hir.Function, span: ast.Span) void {
    const name = callee.decl.name;
    const raw = fmt.alloc_print(b.al(), $"{name}_raw");
    const owner = callee.owner ?? return;
    if (method_of(b.x.c.w, owner, raw) == null) return;
    const at = b.at(span);
    const i = b.x.c.span_text(at).last_index_of(fmt.alloc_print(b.al(), $".{name}(")) ?? return;
    const from = at.begin + i as u32 + 1;
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"change to '{raw}' (unlock it by hand)"),
        .{ .unit = at.unit, .begin = from, .end = from + name.len as u32 }, raw
    );
}

// try f(…)、f(…) catch return …：先把 f 的结果存进隐藏的变量再取值；f 标了 @discardable 的，取出来的值也可以不接
fn tried_discardable(e: *const hir.Expr) bool {
    if (e.data != .stmt_expr) return false;
    const body = e.data.stmt_expr.body.stmts.items;
    if (body.len == 0 or body[0].data != .var_ or !body[0].data.var_.local.hidden) return false;
    const made = body[0].data.var_.init ?? return false;
    return made.data == .call and made.data.call.callee.discardable;
}

// “, 'var x = m.lock(); defer x.deinit();'”：短的把整句写出来
fn kept_as(b: *Body, span: ast.Span) []const u8 {
    const text = b.x.c.span_text(b.at(span));
    if (text.len == 0 or text.len > 60 or text.contains("\n")) return "";
    return fmt.alloc_print(b.al(), $", 'var x = {text}; defer x.deinit();'");
}

// 可能出的错没人管。这个函数自己也会出错的先说 try：是交出去还是当场处理，写的人才知道，改法是猜的
fn ignored_error(b: *Body, span: ast.Span, what: []const u8) void {
    const up = b.plain_defer_depth == 0 and (if (b.func) |f| can_fail(f.ty.!.data.function.ret) else false);
    const first = if (up) "hand it on with 'try' in front, or " else "";
    rep(b, "S002", span, $"{what}: {first}handle it with 'catch' or 'if ... else |err|'");
    if (up) b.x.c.guess("write 'try' in front", b.at(.{ .begin = span.begin, .end = span.begin }), "try ");
}

fn expr_stmt(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Stmt {
    switch (e.ty.data) {
        .error_union => ignored_error(b, span, "the error of this call is ignored"),
        .void_, .noreturn, .error_ => {},
        else => {
            if (tail_value(b, e, span) or in_tail_choice(b, span)) {
            } else if (e.data == .call) {
                const callee = e.data.call.callee;
                if (resource_type(e.ty)) {
                    warn(
                        b, "S113", span,
                        $"'{callee.display}' returns a {tname(b, e.ty)}, which has a 'deinit'; ignoring it leaks it: bind it with 'var' and call 'deinit' when done{kept_as(b, span)}{by_hand(b, callee)}"
                    );
                    by_hand_fix(b, callee, span);
                } else if (!callee.discardable) {
                    warn(
                        b, "S101", span,
                        $"the return value of '{callee.display}' ({tname(b, e.ty)}) is not used; write '_ = …' to discard it"
                    );
                    fix(b, "discard the value with '_ = '", .{ .begin = span.begin, .end = span.begin }, "_ = ");
                }
            } else if (!tried_discardable(e)) {
                rep(b, "S002", span, $"the value ({tname(b, e.ty)}) is not used; write '_ = …' to discard it");
                fix(b, "discard the value with '_ = '", .{ .begin = span.begin, .end = span.begin }, "_ = ");
            }
        },
    }
    return st(b, span, .{ .expr = e });
}

/// 放掉它的方法叫什么：deinit；系统那边开着的（文件、连接、监听）是标了 @releases 的 close。没有要放的是空的
pub fn release_name(t: *Type) []const u8 {
    const nd = t.named() ?? return "";
    if (nd.methods.contains("deinit")) return "deinit";
    const m = nd.methods.get("close") ?? return "";
    return if (has_attr(m.decl.attrs, "releases")) "close" else "";
}

// 打开它的那次调用会失败（try fs.open(…)）：是新开的。不会失败的是给看看的（io.stdin()、log.file）
fn opens(e: *const hir.Expr) bool {
    const x = if (e.data is .stmt_expr x) x else return false;
    if (x.body.stmts.items.len == 0) return false;
    const v = if (x.body.stmts.items[0].data is .var_ v) v else return false;
    return v.local.ty.data == .error_union and v.init != null and !is_place(v.init);
}

pub fn resource_type(t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.methods.contains("deinit");
}

// var jobs = [Job{ … }, Job{ … }]：别的语言的数组，语法错已经报了、照元组读进来的。每项类型一样的当数组接着查，
// 后面的 jobs[0]、for j in jobs 不跟着报一串
fn bracket_list(b: *Body, span: ast.Span, t: *Type) ?*Type {
    if (t.data != .struct_ or t.data.struct_.shape != .tuple or t.data.struct_.fields.items.len == 0) return null;
    if (!b.x.c.span_text(b.at(span)).starts_with("[")) return null;
    const one = t.data.struct_.fields.items[0].ty;
    for f in t.data.struct_.fields.items { if (f.ty != one) return null; }
    return b.tt().array(one, t.data.struct_.fields.items.len);
}

fn local_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.pattern != null) return destructure_var(b, n, v);
    if (v.is_comptime and !at_compile_time(b)) return comptime_local(b, n, v); // 类型函数、comptime { … } 里就是普通的变量（都在编译期跑）
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    // const walk: Fn(*Node) void = |n| => { … walk(kid) … };：写了类型的先有名字，里面能自己调自己（捕获是取地址，调的时候早就赋好了）
    const itself = v.value != null and v.value.data == .lambda;
    const early: ?*hir.Local = if (itself and t != null and t.data == .closure) declare_var(b, v, t) else null;
    if (itself and early == null) b.naming = v.name;
    defer b.naming = "";
    var init: ?*hir.Expr = null;
    var later: ?*const hir.LaterWarning = null;
    if (v.value) |written| {
        const value = if (!v.is_const and t == null) growing_query(b, written) ?? written else written;
        if (value.data == .undefined_lit) {
            if (t == null) rep(b, "S006", value.span, $"'undefined' needs a type: write 'var x: T = undefined;'");
        } else if (v.is_const and t == null and is_type_decl_node(value)) {
            // const Local = struct { … };：函数里声明的类型，同局部的类型别名（不生成变量，当类型、当值用都是它）
            const f = b.func;
            // 增量重查的：名字和上一版的分开（实例按名字认，不然 List(Arch) 会拿到上一版的 Arch 的）
            const again = if (b.x.c.w.edits == 0) "" else fmt.alloc_print(b.al(), $"'{b.x.c.w.edits}");
            const symbol = if (f != null) fmt.alloc_print(b.al(), $"{f.symbol}.{v.name}{again}") else v.name;
            const lt = local_type(with_consts(b, value), value, v.name, symbol, v.name_span, b.x.owner, null, v.attrs);
            const l = declare_local(b, v.name, v.name_span, b.tt().meta_t, false);
            b.ct_values.put(b.al(), l, type_value(b, lt, value.span));
            return st(b, n.span, .{ .block = new_block(b, n.span) });
        } else {
            if (t == null and branches_literal(value) and !n_text(b, value.span).contains("'")) {
                // const k = if (on) 1.0 else 0.45;：说到底是这个名字要写类型
                const ty: []const u8 = if (n_text(b, value.span).contains(".")) "f64" else "i32";
                const word: []const u8 = if (v.is_const) "const" else "var";
                rep(
                    b, "S006", value.span,
                    $"both branches are literals, so '{v.name}' needs a type: '{word} {v.name}: {ty} = …'"
                );
                const at = b.at(.{ .begin = v.name_span.end, .end = v.name_span.end });
                const new = fmt.alloc_print(b.al(), $": {ty}");
                b.x.c.guess(fmt.alloc_print(b.al(), $"write '{v.name}{new}'"), at, new);
                declare_local(b, v.name, v.name_span, b.tt().error_t, false).used = true;
                return null;
            }
            const outer = b.binding;
            b.binding = true;
            const e = if (is_tuple_alias(b.x.c, v)) type_value(b, resolve_type(b.ctx(), value), value.span)
                else expr(b, value, t);
            b.binding = outer;
            later = b.later;
            b.later = null;
            init = e;
            if (v.is_const) note_local_view(b, v.name_span, value);
            if (t == null) {
                var it = e.ty;
                if (it.is_untyped() and v.is_const) { // const n = 4;：不生成变量，用到的地方直接是这个常量
                    if (e.data == .int or e.data == .rat) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, e);
                        return st(b, n.span, .{ .block = new_block(b, n.span) });
                    }
                }
                // const W = #Int(.unsigned, 2 * #bits(T));：局部的类型别名，同上不生成变量，当类型、当值用都是这个类型（自己定的，十进制的实现要）
                if (it.data == .meta and v.is_const and !in_type_fn(b)) {
                    const k = ct_known(e);
                    if (k.data == .type_value) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, k);
                        return st(b, n.span, .{ .block = new_block(b, n.span) });
                    }
                }
                if (it.is_untyped()) {
                    const real = it.data == .untyped_float; // w - 30：w 是没写类型的小数常量，写 i32 就错了
                    if (v.is_const) {
                        rep(
                            b, "S006", value.span,
                            $"this constant isn't known when compiling, so it needs a type: 'const {v.name}: {if (real) "f64" else "i32"} = …'"
                        );
                    } else {
                        // 小数写 f64（别的语言里也是它）；整数看后面拿它当不当下标：当的写 usize，不然写 i32 是猜的
                        const index = value.data == .int_lit and used_as_index(b, v.name, v.name_span.end);
                        const kind = if (real) "f64" else if (index) "usize" else "i32";
                        const what = if (value.data == .int_lit or value.data == .float_lit) "literal" else "constant";
                        rep(
                            b, "S006", value.span,
                            $"this {what} has no type to land on; write it: 'var {v.name}: {kind} = …'{if (index) " (it's used as an index)" else ""}"
                        );
                        if ((value.data == .int_lit or real) and v.name_span.end > v.name_span.begin) {
                            const ty = fmt.alloc_print(b.al(), $": {kind}");
                            const title = fmt.alloc_print(b.al(), $"write '{v.name}{ty}'");
                            const at = b.at(.{ .begin = v.name_span.end, .end = v.name_span.end });
                            if (real or index or only_counts(b, v.name, v.name_span.end))
                                b.x.c.fix(title, at, ty)
                            else b.x.c.guess(title, at, ty);
                        }
                    }
                    it = b.tt().error_t;
                }
                if (bracket_list(b, value.span, it)) |array| {
                    it = array;
                    init = mk(b, array, value.span, .undef);
                }
                t = it;
            }
        }
    } else if (v.name.len != 0) { // 名字都没读出来的（const defer = …）：语法错已经报了
        rep(b, "S019", v.name_span, $"a local needs an initial value (write '= undefined' to leave it uninitialized)");
        if (v.ty) |x|
            b.x.c.guess("write '= undefined'", b.at(.{ .begin = x.span.end, .end = x.span.end }), " = undefined");
    }
    var ty = t ?? b.tt().error_t;
    // 泛型的实例里 const r = f(); 碰上不给东西的 f：留着（同 Zig），后面的 if (R == void)、return r 照样对
    if (ty.data == .noreturn or (ty.data == .void_ and b.x.env == null)) {
        const gives = if (v.value) |x| (if (x.data is .call c and ty.data == .void_) n_text(b, c.callee.span) else "")
            else "";
        const how = if (gives.len == 0 or gives.len > 40) ""
            else fmt.alloc_print(b.al(), $": '{gives}' gives nothing back, call it on a line of its own");
        rep(b, "S002", v.name_span, $"a variable can't have type {tname(b, ty)}{how}");
        ty = b.tt().error_t;
    }
    // 类型函数、comptime { … }、签名里只有编译期类型的函数（只在编译期调）整块在编译期跑：只在编译期有的值也能放进变量
    const at_ct = at_compile_time(b);
    if (ty.data == .enum_literal and !at_ct) { // 没写类型的 .名字：原来是 S006（要有可落的类型）
        rep(b, "S006", v.name_span, $"'{v.name}' needs a type for its enum literal: 'const {v.name}: E = .name;'");
        ty = b.tt().error_t;
    } else if (types.comptime_only(ty) and !at_ct) { // 类型、#fields 的项：编译期跑的代码以外不能存进变量
        const word = if (v.is_const) "const" else "var";
        rep(
            b, "S019", v.name_span,
            $"'{v.name}' would hold {tname(b, ty)}, which only exists at compile time: write 'comptime {word} {v.name} = …'"
        );
        const at = b.at(v.name_span);
        const before = b.x.c.w.prog.units.items[at.unit].text[0..at.begin].trim_end();
        if (before.ends_with(word)) {
            const from = (before.len - word.len) as u32;
            b.x.c.w.fix("write 'comptime' in front", &.{.{
                .span = .{ .unit = at.unit, .begin = from, .end = from },
                .text = "comptime "
            }});
        }
        ty = b.tt().error_t;
    }
    const l = early ?? declare_var(b, v, ty);
    l.later = later;
    l.after = n.span.end;
    if (v.value) |x| l.blank = x.data == .undefined_lit and !is_err(ty) and !l.guessed;
    if (v.is_const) l.init = init;
    if (!v.is_const and ty.data in .{ .struct_, .array }) if (init) |e| {
        if (is_place(e)) l.copy_of = e;
    };
    // LSP 的行内提示：推出来的类型。初值上一眼看得出类型的不提（Size{ … }、x as T、List(i32).init(a)、文本和 bool 的字面量）
    if (v.ty == null and !(v.value != null and shows_type(b, v.value, ty)))
        code_index.index_hint(b.x.c, b.at(v.name_span), ty);
    for a in v.attrs {
        if (a.name == "align") l.align = attr_align(b.x, a) else other_attr(b.x.c, a, "a local variable");
    }
    if (resource_type(ty)) {
        if (copied_from(init)) |from| { // 复制了别处的资源：还归原来的地方管，这里放了就放了两次
            warn(
                b, "S112", v.name_span,
                $"'{v.name}' is a copy of a {tname(b, ty)} that still belongs to {from}: don't release it here (it would be released twice); look at it through a pointer ('&…'), clone it to own a copy, or take it out of there with 'mem.replace(&{n_text(b, v.value.!.span)}, .{{}})'"
            );
        } else if (!from_param(init)) { // const x = r ?? return;（r 是形参）：换个名字看，归谁由形参说了算
            b.owned.push(b.al(), l); // S106 要看它释放了没有
            if (init) |e| regions.note_init(b, l, e);
        }
    } else if (init != null and opens(init) and release_name(ty) == "close") b.owned.push(b.al(), l)
    else if (v.is_const and init != null and ty.data == .interface_) {
        l.arena = regions.from_arena(b, init);
        l.plain = regions.frees_each(b, init);
    }
    if (v.is_const and init != null and ty.data == .bool_ and init.data in .{ .logical, .compare, .unary, .local })
        b.conditions.put(b.al(), l, init);
    if (v.is_const and init != null) { // const plan = comptime …、const b = 1 << k（k 是 反射循环 的下标）：编译期也能读
        const k = ct_value(b, init); // 常量和由它们不调函数算出来的折成常量；算不了的原样（运行时才知道）
        if (is_constant(k)) b.const_inits.put(b.al(), l, k);
        if (v.value) |value| l.comptime_init = value.data == .comptime_expr and is_constant(k);
    }
    if (init) |e| { // const p = &x; return p;（S031）
        l.points_to = escaping_local(e);
        l.element_of = element_holder(e);
        lent.put(b, l, e);
        stale.holds(b, l, e, l.depth);
        if (v.value) |value| dangling.adopted(b, l, e, value.span);
    }
    return st(b, n.span, .{ .var_ = .{ .local = l, .init } });
}

// 泛型里 if (is_words(T)) { … }：is_words 是运行时才调的，这一支对每个 T 都要查。条件其实现在就能算、算出来走不到这一支，而里面
// 报了错的：说写成 comptime 就不查它了。taken：条件是什么的时候这一支走不到
fn note_unpruned(b: *Body, cond: *hir.Expr, never: bool, mark: World.Mark) void {
    const w = b.x.c.w;
    if (b.x.env == null or w.errors == mark.errors) return;
    const k = ct_eval(b, cond, cond.span, true) ?? return;
    if (k.data != .bool_ or k.data.bool_ != never) return;
    const text = b.x.c.span_text(cond.span);
    w.note_since(
        mark.diags, cond.span,
        fmt.alloc_print(
            b.al(),
            $"'{text}' is asked at run time, so what's under it is checked for every type: 'if (comptime {text})' leaves out what isn't for this one"
        )
    );
}

pub fn compound_op(k: Tok) ?hir.BinOp {
    return switch (k) {
        .plus_eq => .add,
        .minus_eq => .sub,
        .star_eq => .mul,
        .slash_eq => .div,
        .percent_eq => .rem,
        .plus_percent_eq => .add_wrap,
        .minus_percent_eq => .sub_wrap,
        .star_percent_eq => .mul_wrap,
        .plus_pipe_eq => .add_sat,
        .minus_pipe_eq => .sub_sat,
        .star_pipe_eq => .mul_sat,
        .shl_pipe_eq => .shl_sat,
        .amp_eq => .band,
        .pipe_eq => .bor,
        .caret_eq => .bxor,
        .shl_eq => .shl,
        .shr_eq => .shr,
        else => null,
    };
}

// 一眼看得出不是 null 的值：赋给判过空的变量以后它还是非空
fn surely_present(n: *const ast.Node) bool {
    if (n.data == .int_lit or n.data == .float_lit or n.data == .string_lit or n.data == .istring) return true;
    if (n.data != .binary) return false;
    const op = n.data.binary.op;
    return op != .question2 and op != .kw_catch;
}

pub fn assigned_names(a: mem.Allocator, n: *ast.Node, out: *RawList([]const u8)) void {
    ast.visit(a, n, |x| => {
        if (x.data is .assign s) {
            if (s.op == .eq and !surely_present(s.rhs) and (s.lhs.data == .ident or s.lhs.data == .anon_init))
                idents_in(a, s.lhs, out);
        }
    });
}

// 赋值写到的一处：p.next.val = … 是 p 和 next、val；b.* = … 只有 b
pub const Place = struct {
    root: []const u8,
    names: []const []const u8 = &.{},

    // 写它会不会换掉 path 这条路径上的哪一段：它的名字依次都在 path 里（p.next 换掉 p.next、p.next.b；p.val 和 p.next.val 换不掉 p.next）
    pub fn reaches(self: Place, path: []const []const u8) bool {
        var at: usize = 0;
        for name in path { if (at < self.names.len and self.names[at] == name) at += 1; }
        return at == self.names.len;
    }
};

// n 里各个赋值（= 和复合的都算）写到哪
pub fn assigned_places(@arena a: mem.Allocator, n: *ast.Node, out: *RawList(Place)) void {
    ast.visit(a, n, |x| => { if (x.data is .assign s) place_of(a, s.lhs, out); });
}

fn place_of(@arena a: mem.Allocator, lhs: *ast.Node, out: *RawList(Place)) void {
    var names: RawList([]const u8) = .{};
    var at = lhs;
    while (true) {
        switch (at.data) {
            .ident => |root| {
                names.items.reverse();
                out.push(a, .{ .root, .names = names.items });
                return;
            },
            .field => |f| {
                names.push(a, f.name);
                at = f.base;
            },
            .deref, .unwrap_error => |p| at = p,
            .index, .slice, .call => return, // xs[i].f = …、get(p).f = …：判过的路径里没有下标和调用，写不到（别名的取的时候会查）
            .anon_init => |items| { // .{ a.x, b } = …
                for it in items { place_of(a, it.value, out); }
                return;
            },
            else => { // 别的写法分不清写到哪：出现的名字底下的都算
                var roots: RawList([]const u8) = .{};
                idents_in(a, at, &roots);
                for root in roots.items { out.push(a, .{ .root }); }
                return;
            },
        }
    }
}

fn idents_in(a: mem.Allocator, n: *ast.Node, out: *RawList([]const u8)) void {
    ast.visit(a, n, |x| => { if (x.data is .ident name) out.push(a, name); });
}

// var dir = path.join(a, x, y); dir = s.trim(); —— 没写类型的变量照头一个值成了 []u8，后来要放只读的一段：说类型从哪来、怎么写
fn read_only_into(b: *Body, a: ast.Assign, lhs: *hir.Expr, e: *hir.Expr) bool {
    const l = if (lhs.data is .local l) l else return false;
    const want = if (l.ty.data is .slice s) s else return false;
    const got = if (e.ty.data is .slice s) s else return false;
    if (want.is_const or !got.is_const or want.elem != got.elem or l.span.end >= a.rhs.span.begin) return false;
    const after = b.x.c.span_text(b.at(.{ .begin = l.span.end, .end = a.rhs.span.begin }));
    if (!after.trim_start().starts_with("=")) return false; // 自己写了类型的
    const t = tname(b, e.ty);
    rep(
        b, "S002", a.rhs.span,
        $"'{l.name}' is a {tname(b, l.ty)} because its first value is one, and this is read-only ({t}): to hold both, write 'var {l.name}: {t} = …'"
    );
    b.x.c.guess(
        fmt.alloc_print(b.al(), $"declare '{l.name}' as {t}"),
        b.at(.{ .begin = l.span.end, .end = l.span.end }),
        fmt.alloc_print(b.al(), $": {t}")
    );
    return true;
}

pub fn assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    if (a.lhs.data == .anon_init and a.op == .eq) return destructure_assign(b, n, a);
    if (ct_var_of(b, a.lhs)) |cv| return comptime_assign(b, n, a, cv);
    if (a.lhs.data == .ident and a.lhs.data.ident == "_" and a.op == .eq) {
        b.dropping = a.rhs;
        var e = check(b, a.rhs, null);
        b.dropping = null;
        if (e.ty.data == .error_union) {
            ignored_error(b, a.rhs.span, fmt.alloc_print(b.al(), $"cannot discard {tname(b, e.ty)} with '_ ='"));
        }
        if (resource_type(e.ty) and copied_from(e) == null) {
            warn(
                b, "S113", a.rhs.span,
                $"this {tname(b, e.ty)} has a 'deinit', and '_ =' drops it without releasing it (a leak): bind it with 'var' and call 'deinit' when done"
            );
        }
        if (e.ty.is_untyped()) e = mk(b, b.tt().void_t, a.rhs.span, .undef); // 丢掉一个字面量：什么都不用算
        return st(b, n.span, .{ .expr = e });
    }
    // 整个赋值要的是变量本身（判过空也不缩小）；复合赋值改的是载荷
    const quiet = b.quiet_stale;
    if (a.op == .eq) b.quiet_stale = true; // 往悬空的变量里存新的值不算读它（复合赋值是先读的：照常报）
    const lhs = check_target(b, a.lhs, a.op == .eq);
    if (a.op == .eq) warn_set_to_itself(b, a);
    b.quiet_stale = quiet;
    // 写的地方是经悬空的指针、切片到的（p.* = 1、ids[0] = 1）：同读它
    if (!quiet) {
        if (reached_through(lhs)) |t| {
            const hit = t.field == -1 or t.l.stale_field == -1 or (t.field >= 0 and t.field == t.l.stale_field);
            if (t.l.stale != null and hit) report_stale(b, t.l, a.lhs.span);
            if (t.l.dead_store != null) dangling.read_after(b, t.l, a.lhs.span);
        }
    }
    if (b.bit_fields.get(lhs)) |bf| return bit_assign(b, n, a, bf); // f.level = 3、m.alt = true
    if (!is_err(lhs.ty)) {
        if (!is_place(lhs)) {
            // const k = 5; k = 6;：没落地的常量读出来就是那个数，不是变量——照“给 const 赋值”说
            var said = false;
            if (a.lhs.data == .ident) {
                if (b.find_local(a.lhs.data.ident)) |l| {
                    // const total = 0; … total += x：照 x 的类型声明成变量
                    const by = if (l.ty.is_untyped()) check(b, a.rhs, null).ty else null;
                    const known = if (by) |t| (if (t.is_int() or t.is_float()) t else null) else null;
                    said = declared_const(b, l, a.lhs.span, known, true);
                    if (said and by != null) return null;
                }
            }
            // m.get_or_put(a, k, 0) += 1：调用给的是指着那个值的指针，要改的是它指着的
            const to = if (lhs.ty.data is .pointer p and !p.many and !p.is_const) lhs.data == .call
                or lhs.data == .stmt_expr
                else false;
            if (!said and to) {
                const text = b.x.c.span_text(b.at(a.lhs.span));
                rep(
                    b, "S009", a.lhs.span,
                    $"this gives a pointer to the value: write '{text}.*' to change what it points at"
                );
                b.x.c.fix("write '.*'", b.at(.{ .begin = a.lhs.span.end, .end = a.lhs.span.end }), ".*");
                _ = check(b, a.rhs, lhs.ty.data.pointer.elem);
                return null;
            }
            // xs[1..4] = true：一段一起改是 fill（一个值）、mem.copy（另一段）
            if (!said and a.lhs.data == .slice and lhs.ty.data == .slice) {
                const text = b.x.c.span_text(b.at(a.lhs.span));
                const value = b.x.c.span_text(b.at(a.rhs.span));
                const list = a.rhs.data is .anon_init xs and (xs.len != 1 or lhs.ty.data.slice.elem.data != .struct_);
                const one = check(
                    b, a.rhs, if (list) b.tt().array(lhs.ty.data.slice.elem, a.rhs.data.anon_init.len as u64) else null
                );
                if (is_err(one.ty)) return null;
                if (list or one.ty.data == .slice or one.ty.data == .array) {
                    const from = if (list) fmt.alloc_print(b.al(), $"&{value}") else value;
                    const new = fmt.alloc_print(b.al(), $"mem.copy({text}, {from})");
                    rep(b, "S009", a.lhs.span, $"part of an array is copied over: '{new}'");
                    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(a.lhs.span.to(a.rhs.span)), new);
                    return null;
                }
                rep(b, "S009", a.lhs.span, $"to set a whole part at once write '{text}.fill({value})'");
                b.x.c.fix(
                    fmt.alloc_print(b.al(), $"write '{text}.fill({value})'"), b.at(a.lhs.span.to(a.rhs.span)),
                    fmt.alloc_print(b.al(), $"{text}.fill({value})")
                );
                return null;
            }
            if (!said) rep(b, "S009", a.lhs.span, $"{not_a_place(lhs)}");
        } else if (!is_mutable(lhs)) {
            // for *p in xs { p = …; }：p 指着那一项，写的是 p.*
            if (lhs.data == .local and lhs.ty.data == .pointer and loop_item(b.x.c, lhs.data.local.span)) {
                const text = b.x.c.span_text(b.at(a.lhs.span));
                rep(b, "S009", a.lhs.span, $"'{text}' points at the loop's item: write '{text}.* = …' to change it");
                b.x.c.fix("write '.*'", b.at(.{ .begin = a.lhs.span.end, .end = a.lhs.span.end }), ".*");
                _ = check(b, a.rhs, lhs.ty.data.pointer.elem);
                return null;
            }
            constant_target(b, lhs, a.lhs.span);
        }
    }
    // 左边报过错：右边要靠它定类型的（.{ … }、.名字、各支是字面量的 switch）别再报一条“没有类型”
    if (is_err(lhs.ty) and a.rhs.data in .{ .switch_expr, .if_expr, .anon_init, .enum_lit, .lambda }) {
        shadow_expr(b, a.rhs);
        return null;
    }
    if (b.masks.items.len > 0 and !is_err(lhs.ty)) return masked_assign(b, n, a, lhs);
    if (a.op == .eq) {
        const given = check(b, a.rhs, lhs.ty);
        const rhs = if (read_only_into(b, a, lhs, given)) error_expr(b, a.rhs.span) else handed(b, given, lhs.ty);
        b.forget_assigned(n);
        dangling.assigned(b, lhs);
        stale.assigned(b, lhs, rhs, n.span);
        if (lhs.data is .local l) stale.holds(b, l, rhs, b.depth);
        check_escape(b, rhs, a.rhs.span, lhs); // 存进全局、经指针参数能到的地方（别的地方 escape_key 是空的，不管）
        if (place_local(lhs)) |l| l.replaced = true;
        if (lhs.data == .local) { // 最后一次赋值指着谁
            lhs.data.local.points_to = escaping_local(rhs);
            lent.put(b, lhs.data.local, rhs);
            lhs.data.local.points_field = -1;
        } else if (place_local(lhs)) |l| {
            // 存进局部变量自己的一格（b.items = &xs、arr[0] = &x）：之后把这个变量整个带出函数，里面的地址就悬空了。
            // 同一个字段后来换成别的（堆上的一份）就不算了；更里面的格子分不清哪一格，记上就不清
            const which: i32 = if (lhs.data == .field
                and lhs.data.field.base.data == .local) lhs.data.field.index as i32
                else -2;
            if (escaping_local(rhs)) |p| {
                // 指着的在更里层的块里：出了那个块再读就报了（stale 那条），这里不重复记
                if (p != l and p.depth <= l.depth) {
                    l.points_to = p;
                    l.points_field = which;
                }
            } else if (l.points_to != null and which >= 0 and which == l.points_field) {
                l.points_to = null;
            }
        }
        note_borrow(b, lhs, rhs, a.rhs.span);
        if (place_local(lhs)) |l| dangling.adopted(b, l, rhs, a.rhs.span);
        dangling.stored(b, lhs, rhs, n.span);
        if (rhs.data == .opt_wrap) b.assume_stored(lhs);
        return st(b, n.span, .{ .assign = .{ .lhs, .rhs } });
    }
    if (lhs.ty.named() != null) {
        const tok = tok_text(a.op);
        const in_place = fmt.alloc_print(b.al(), $"operator{tok}");
        const bin_name = fmt.alloc_print(b.al(), $"operator{tok[0 .. ^1]}");
        if (op_type(lhs.ty, &.{ in_place, bin_name })) |t| return op_assign(b, n, a, lhs, t); // a += b：operator+= 或者 a = a + b
    }
    if (lhs.ty.data == .vector) { // v += w、v *= 2.0：同 v = v + w（标量广播）；矩阵乘矩阵要写 m = m * n
        const vop = compound_op(a.op).!; // 解析器只给这几种复合赋值
        const bin = vector_binary(b, vop, lhs, check(b, a.rhs, lhs.ty), n.span, n.span);
        if (bin.data != .binary) {
            if (!is_err(bin.ty))
                rep(b, "S002", n.span, $"'*=' on a matrix only scales it; write 'm = m * n' for a matrix product");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op = vop, .lhs, .rhs = bin.data.binary.rhs } });
    }
    const op = compound_op(a.op).!;
    if (op == .add and lhs.ty.data == .slice and !types.is_string(lhs.ty)) { // xs += x、xs += [x]：别的语言里往列表里加
        shadow_expr(b, a.rhs);
        rep(
            b, "S002", n.span,
            $"a slice has a fixed length, so '+=' can't add to it: a list that grows is 'List(T)' ('var xs = List(T).init(a);', then 'xs.push(x)' or 'xs.append_slice(more)'; import std.core.collections.{{List}})"
        );
        return null;
    }
    if (lhs.ty.is_decimal() or lhs.ty.is_fixed()) return number_assign(b, n, a, lhs, op);
    if (flags_enum(lhs.ty)) { // x |= .ctrl：位标志只有 | & ^
        if (op != .bor and op != .band and op != .bxor) {
            rep(b, "S002", n.span, $"'{tok_text(a.op)}' doesn't apply to flags (use |= &= ^=)");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs = expr(b, a.rhs, lhs.ty) } });
    }
    var rhs: *hir.Expr = undefined;
    if (lhs.ty.data == .pointer and lhs.ty.data.pointer.many and (op == .add or op == .sub)) {
        rhs = pointer_offset(b, a.rhs);
    } else if (op == .shl or op == .shr or op == .shl_sat) {
        rhs = shift_amount(b, check(b, a.rhs, null), lhs.ty, op == .shl_sat);
    } else {
        rhs = expr(b, a.rhs, lhs.ty);
        if (!arith_ok(b, op, lhs.ty, n.span)) return null;
        note_add(b, lhs, rhs);
    }
    return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs } });
}

// 能不能赋值、取地址：局部变量、全局变量、字段、元素、解引用、联合的载荷、可选的值（可以为空的指针的不是）
// 不能赋值的是什么：常见的几种说出为什么、该怎么写
fn not_a_place(e: *hir.Expr) []const u8 {
    switch (e.data) {
        .len => |base| return if (base.ty.data == .array) "an array's 'len' is fixed, it can't be assigned"
            else "a slice's 'len' can't be assigned: take a shorter slice, e.g. 's = s[0..n]'",
        .cast => |c| {
            if (c.kind == .slice_ptr) return "a slice's 'ptr' can't be assigned: make a new slice";
        },
        else => {},
    }
    var root = e; // x.f.g、x[i].f：最里面的那个值
    while (true) {
        root = switch (root.data) {
            .field => |f| f.base,
            .index => |ix| ix.base,
            .opt_value => |o| o.opt, // xs.last().!.n += 1
            .err_value => |v| v,
            else => break,
        };
    }
    if (e.data == .call and e.data.call.callee.decl.name == "operator[]")
        return "can't assign to this: its 'operator[]' gives a value; one that gives a pointer ('fn operator[](self: *Self, …) *T') can be assigned through (keep the one with 'self: *const Self' for reading)";
    if (root != e and root.data == .call) {
        if (root.data.call.callee.decl.name == "last")
            return "can't assign into the value 'last()' returned (it's a copy, the change would be lost): the element itself is 'xs.items[^1]' ('xs[^1]' of a slice)";
        return "can't assign into the value a call returned (it's a temporary, the change would be lost): store it in a 'var' first";
    }
    return "can't assign to this: only variables, fields and elements can be assigned";
}

pub fn is_place(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base) or f.base.ty.data == .pointer,
        .payload => |p| is_place(p.base),
        // 可以为空的指针（?*T）里面的值和它自己在同一个位置上；可以为空的函数指针不算（没人要它的地址）
        .opt_value => |o| o.opt.ty.data.optional.data != .function and is_place(o.opt),
        .err_value => |eu| is_place(eu),
        .index => |ix| !types.elems_inline(ix.base.ty) or is_place(ix.base),
        .stmt_expr => |x| if (x.value) |v| through_pointer(v) else false, // f()[^1]：基底先存进隐藏变量，元素照样有地址
        else => false,
    };
}

// 经指针、切片够到的（不是临时值自己的一部分）
fn through_pointer(e: *hir.Expr) bool {
    return switch (e.data) {
        .deref => true,
        .index => |ix| !types.elems_inline(ix.base.ty) or through_pointer(ix.base),
        .field => |f| f.base.ty.data == .pointer or through_pointer(f.base),
        else => false,
    };
}

// 写不了的地方：是这个函数里一个 const 的局部变量（或者它的字段、元素）时说出名字，带上“声明处的 const 换成 var”的改法；
// 参数说出是参数；别的（经只读的指针、切片，捕获）照旧
// 这个位置最外面是哪个变量：todo.items[0].done 的 todo（经过指针、切片的不算：改的不是它自己）
pub fn root_of(lhs: *hir.Expr) *hir.Expr {
    var root = lhs;
    while (true) {
        root = switch (root.data) {
            .field => |f| if (f.base.ty.data == .pointer) break else f.base,
            .payload => |p| p.base,
            .opt_value => |o| o.opt,
            .err_value => |eu| eu,
            .index => |ix| if (ix.base.ty.data == .array) ix.base else break,
            else => break,
        };
    }
    return root;
}

// 刚报的那条带上改法（猜的：也可能是要改调用方的）：参数改叫 n_in，体的开头 var n = n_in;
fn copy_param(b: *Body, l: *const hir.Local) void {
    const func = b.func ?? return;
    const body = func.decl.body ?? return;
    if (l.span.begin >= body.span.begin or l.span.unit != b.x.c.unit) return; // lambda 的
    const at = b.at(body.span);
    const text = b.x.c.w.prog.units.items[at.unit].text;
    if (text[at.begin] != '{') return;
    const line = if (text[0..at.begin].last_index_of("\n")) |i| i + 1 else 0;
    var indent: usize = 0;
    while (text[line + indent] == ' ') indent += 1;
    const pad = "                                "[0..#min(indent + 4, 32)];
    b.x.c.guess_all(fmt.alloc_print(b.al(), $"copy it: 'var {l.name} = {l.name}_in;'"), &.{
        .{ .span = l.span, .text = fmt.alloc_print(b.al(), $"{l.name}_in") },
        .{
            .span = .{ .unit = at.unit, .begin = at.begin + 1, .end = at.begin + 1 },
            .text = fmt.alloc_print(b.al(), $"\n{pad}var {l.name} = {l.name}_in;")
        }
    });
}

fn constant_target(b: *Body, lhs: *hir.Expr, span: ast.Span) void {
    const root = root_of(lhs);
    if (root.data == .local and !root.data.local.is_mut and !root.data.local.hidden) {
        const l = root.data.local;
        const c = b.x.c;
        if (l.is_param) {
            rep(
                b, "S009", span,
                $"'{l.name}' is a parameter and can't be changed: copy it into a 'var', or take a '*T' to change the caller's value"
            );
            return copy_param(b, l);
        }
        if (loop_item(c, l.span)) // for x in xs { x = 1; }：x 是那一项的拷贝
            return rep(
                b, "S009", span,
                $"'{l.name}' is the loop's item (a copy) and can't be changed: to change the elements loop over pointers, 'for *{l.name} in …', and write '{l.name}.* = …'"
            );
        if (copied_out(b, l, span, "this can't be changed:")) return;
        if (declared_const(b, l, span, null, root == lhs)) return;
    }
    if (root.data == .global and !root.data.global.is_mut) { // 模块里的 const：同上，名字说出来
        const g = root.data.global;
        const at = Span{ .unit = g.unit, .begin = g.span.begin, .end = g.span.end };
        if (const_keyword(b.x.c, at, g.name)) |keyword| {
            rep(b, "S009", span, $"'{g.name}' is declared 'const': declare it with 'var' to change it");
            return b.x.c.guess(fmt.alloc_print(b.al(), $"declare '{g.name}' with 'var'"), keyword, "var");
        }
    }
    rep(b, "S009", span, $"can't assign through a constant (declare it with 'var', or use a *T pointer)");
}

// 初值的写法里是不是已经看得出 t 这个类型：类型的字面量、as、字面量的文本 / 字符 / bool，
// 类型名上调的函数正好返回这个类型（T.init(…)、T.zero()；前面带 try 的也算）
fn shows_type(b: *Body, value: *ast.Node, t: *Type) bool {
    switch (value.data) {
        .typed_init, .as_expr, .string_lit, .istring, .char_lit, .bool_lit => return true,
        .try_expr => |inner| return shows_type(b, inner, t),
        .call => |c| {
            if (c.callee.data != .field) return false;
            return b.x.c.span_text(b.at(c.callee.data.field.base.span)) == tname(b, t);
        },
        else => return false,
    }
}

// 名字前面写的 const 在哪：声明就是 “const 名字” 这个样子的才有（解构、捕获出来的没有）
pub fn const_keyword(c: *Checker, name_at: Span, name: []const u8) ?Span {
    if (name_at.begin < 6 or c.span_text(name_at) != name) return null;
    const keyword = Span{ .unit = name_at.unit, .begin = name_at.begin - 6, .end = name_at.begin - 1 };
    return if (c.span_text(keyword) == "const") keyword else null;
}

/// l 是 const 声明的：带上换成 var 的改法
pub fn var_fix(b: *Body, l: *const hir.Local) void {
    if (l.is_mut or l.is_param or l.hidden) return;
    const keyword = const_keyword(b.x.c, l.span, l.name) ?? return;
    b.x.c.fix(fmt.alloc_print(b.al(), $"declare '{l.name}' with 'var'"), keyword, "var");
}

// 给 const 的局部变量赋值：报出来、带上把 const 换成 var 的改法。不是这种声明的返回 false（别的说法由调用的地方报）。
// by：赋的是什么类型的数，没定类型的常量照它声明；不知道是 null
fn declared_const(b: *Body, l: *hir.Local, span: ast.Span, by: ?*Type, whole: bool) bool {
    if (l.is_mut or l.is_param or l.hidden) return false;
    const keyword = const_keyword(b.x.c, l.span, l.name) ?? return false;
    if (whole == false) if (pointing(b, l)) |own| {
        rep(
            b, "S009", span,
            $"'{l.name}' is a copy, and declared 'const': to change the one it came from point at it, '{own}'; to change just the copy declare it with 'var'"
        );
        return true;
    };
    rep(b, "S009", span, $"'{l.name}' is declared 'const': declare it with 'var' to change it");
    const title = fmt.alloc_print(b.al(), $"declare '{l.name}' with 'var'");
    if (!l.ty.is_untyped()) {
        b.x.c.fix(title, keyword, "var");
    } else if (b.ct_values.get(l)) |v| {
        // const k = 5;：变量得有类型——同 S006 的猜法，整数写 i32、小数写 f64
        const ty = if (by) |t| fmt.alloc_print(b.al(), $": {tname(b, t)}")
            else if (v.data == .rat) ": f64"
            else ": i32";
        const after = Span{ .unit = l.span.unit, .begin = l.span.end, .end = l.span.end };
        const edits = [2]Edit{ .{ .span = keyword, .text = "var" }, .{ .span = after, .text = ty } };
        if (by != null) b.x.c.w.fix(title, &edits) else b.x.c.guess_all(title, &edits);
    }
    return true;
}

pub fn is_mutable(e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| l.is_mut,
        .global => |g| g.is_mut,
        .deref => |p| !p.ty.data.pointer.is_const,
        .field => |f| if (f.base.ty.data == .pointer) !f.base.ty.data.pointer.is_const else is_mutable(f.base),
        .payload => |p| is_mutable(p.base),
        .opt_value => |o| is_mutable(o.opt),
        .err_value => |eu| is_mutable(eu),
        .index => |ix| switch (ix.base.ty.data) {
            .slice => |s| !s.is_const,
            .pointer => |p| !p.is_const,
            .gpu_buffer => |g| g.writable, // gpu.Buffer(T) 只读、gpu.RwBuffer(T) 能写
            else => is_mutable(ix.base),
        },
        .stmt_expr => |x| if (x.value) |v| is_mutable(v) else false,
        else => false,
    };
}

// 走得到下一句吗（S104）：break / continue 也算走不下去
pub fn diverges(s: *const hir.Stmt) bool {
    return diverges_in(s, false);
}

// 只在这个实例 / 平台上走不下去的也算：编译期就知道条件的 if、switch（查的时候换成了 if (true) { 走到的那支 }）走到的那支走不下去
fn diverges_here(s: *const hir.Stmt) bool {
    return diverges_in(s, true);
}

fn diverges_in(s: *const hir.Stmt, here: bool) bool {
    switch (s.data) {
        .break_, .continue_ => return true,
        .block => |blk| {
            for x in blk.stmts.items {
                if (diverges_in(x, here)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.otherwise == null)
                return here and i.cond.data == .bool_ and i.cond.data.bool_ and diverges_in(i.then, here);
            return diverges_in(i.then, here) and diverges_in(i.otherwise, here);
        },
        .switch_ => |w| {
            for c in w.cases {
                if (!diverges_in(c.body.!, here)) return false;
            }
            return w.otherwise == null or diverges_in(w.otherwise, here);
        },
        // const t = 编译期是空的 ?? continue：查的时候只剩右边（optionals 的 coalesce）
        .var_ => |v| return here and v.init != null and gone_in(v.init),
        .expr => |e| return terminates(s) or (here and gone_in(e)),
        else => return terminates(s),
    }
}

fn gone_in(e: *const hir.Expr) bool {
    if (e.data is .stmt_expr x) { for s in x.body.stmts.items { if (diverges_in(s, true)) return true; } }
    return false;
}

// 函数一定走不到末尾：return、unreachable、调 noreturn、两边都走不到末尾的 if、一直转又不 break 的 while
pub fn terminates(s: *const hir.Stmt) bool {
    switch (s.data) {
        .return_, .unreachable_ => return true,
        .block => |blk| {
            for x in blk.stmts.items {
                if (terminates(x)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.cond.data == .bool_ and i.cond.data.bool_) return terminates(i.then);
            return i.otherwise != null and terminates(i.then) and terminates(i.otherwise);
        },
        .while_ => |w| {
            if (w.once) return terminates(w.body.!) and !has_break(w.body.!, w);
            return w.cond == null and !has_break(w.body.!, w);
        },
        .expr => |e| return e.ty.data == .noreturn,
        .var_ => |v| { // const x = 编译期是空的 ?? return
            if (v.init == null or v.init.data != .stmt_expr) return false;
            for x in v.init.data.stmt_expr.body.stmts.items { if (terminates(x)) return true; }
            return false;
        },
        .switch_ => |w| { // 没有 else 时穷尽过（检查过）：每个分支都走不到末尾就走不到
            for c in w.cases {
                if (!terminates(c.body.!)) return false;
            }
            return w.otherwise == null or terminates(w.otherwise);
        },
        else => return false,
    }
}

// s 里有没有跳出 target 的 break：也可能在表达式里（s += (next() ?? break)、if ((f() catch break) > 2)），那时在某一支的语句块里
fn has_break(s: *const hir.Stmt, target: *const hir.While) bool {
    if (s.data is .break_ br) return br.target == target;
    var found = false;
    hir.each_part(s, |e| => {
        found = found or has_break_in(e, target);
    }, |x| => {
        found = found or has_break(x, target);
    });
    return found;
}

fn has_break_in(e: *hir.Expr, target: *const hir.While) bool {
    if (e.data is .stmt_expr x) {
        for s in x.body.stmts.items {
            if (has_break(s, target)) return true;
        }
    }
    var found = false;
    hir.each_child(e, |c| => {
        found = found or has_break_in(c, target);
    });
    return found;
}
