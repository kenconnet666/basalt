//*
语句 → IR（emit.bsl 的 Emitter 用；照 C++ emit_ir.cpp 的“语句”一节）：块和作用域、作用域清理（每个出口各抄一份）、
if / while、break / continue / return、switch。
作用域：Emitter.scopes 记每层作用域登记的第一个 清理操作 在 Emitter.cleanups 里的下标，出作用域时截掉。
*//

import std.core.collections.{List};
import std.core.mem;
import ..sema.hir;
import ..sema.types;
import ..sema.checker.{Span};
import .llvm;
import .emit.{Emitter, Val};
import .exprs;
import .debug;
import .coro;
import .coverage;

pub fn block(e: *Emitter, blk: *hir.Block) void {
    const saved = debug.enter_block(e, blk, blk == e.cur.!.body.!);
    // lambda跑的次数和外面不一样（在 fn 的循环里）；贴进来的 fn 本身不算（体由只转一圈的循环体计）
    push_scope(e);
    const items = blk.stmts.items;
    for s, i in items, [0..) {
        // return / break / continue 以后剩下的语句走不到（没有 goto）：不生成（同 clang 跳过 return 后面没有标号的代码）。
        // 生成的话里面调的函数还是链接的依赖：`if (builtin.os == .windows) return …;` 后面的 Linux 调用会在 Windows 上链接不过。
        // 覆盖率不受影响：跳出以后的区域在下面登记过、计数永远是 0
        if (e.terminated()) break;
        const exits = coverage.exits(e);
        stmt(e, s);
        // 这条语句里有跳出：后面剩下的语句另一个计数。区域从这条语句的末尾开始（同 clang 的间隙区域）：一行跑了几次按这行上各区域的
        // 最大值算，从下一条的开头算的话那行还套在外面的区域里，走不到也算跑过
        if (coverage.exits(e) != exits and i + 1 < items.len) coverage.count(e, &items[i + 1], .{ .unit = s.span.unit, .begin = s.span.end, .end = s.span.end }, blk.span);
    }
    if (!e.terminated()) run_cleanups(e, e.scopes.items.len - 1, .no);
    pop_scope(e);
    debug.restore(e, saved);
}

fn push_scope(e: *Emitter) void {
    e.scopes.push(e.a, e.cleanups.items.len).!;
}

fn pop_scope(e: *Emitter) void {
    e.cleanups.items = e.cleanups.items[0..e.scopes.pop().!];
}

// if / while 的体：自己一层作用域
pub fn stmt_scoped(e: *Emitter, s: *hir.Stmt) void {
    if (s.data == .block) {
        stmt(e, s);
        return;
    }
    push_scope(e);
    stmt(e, s);
    if (!e.terminated()) run_cleanups(e, e.scopes.items.len - 1, .no);
    pop_scope(e);
}

// 按离开作用域的次序倒着执行 defer / errdefer、迭代器释放和帧关闭回调（每个出口各抄一份）；errdefer 只在出错返回时做
pub fn run_cleanups(e: *Emitter, from: usize, errors: hir.ErrExit) void {
    if (from >= e.scopes.items.len) return;
    const start = e.scopes.items[from];
    var i = e.cleanups.items.len;
    while (i > start) {
        i -= 1;
        const item = e.cleanups.items[i];
        const action = item.action;
        if (item.on_error and errors == .no) continue;
        if (e.terminated()) e.dead_block();
        coverage.count_at(e, action, action.span);
        if (item.on_error and errors == .when) {
            var guard = hir.Stmt{ .span = action.span, .data = .{ .if_ = .{ .cond = errors.when, .then = action, .otherwise = null } } };
            stmt(e, &guard);
        } else {
            stmt(e, action);
        }
    }
}

pub fn stmt(e: *Emitter, s: *hir.Stmt) void {
    debug.at(e, s.span);
    switch (s.data) {
        .expr => |x| _ = exprs.emit(e, x),
        .var_ => |v| {
            const l = v.local;
            const slot = e.new_slot(l.ty, l.name);
            if (l.align > e.align_of(l.ty)) e.api.set_alignment(slot, l.align); // @align(64)
            e.locals.put(e.a, l, slot).!;
            const before = if (e.dbg) |d| d.call_count else 0;
            if (v.init) |x| exprs.emit_into(e, x, slot) else if (e.opts.checks) e.fill(slot, 0xAA, l.ty); // undefined：debug 档填 0xAA
            debug.initialized(e, l, slot, before);
        },
        .assign => |x| {
            const dst = exprs.place(e, x.lhs);
            if (e.cat(x.lhs.ty) == .aggregate) {
                // 右边可能读左边（v = .{ .x = v.y, .y = v.x }）：先算进临时的，再拷过去
                const tmp = e.new_slot(x.lhs.ty, "tmp");
                exprs.emit_into(e, x.rhs, tmp);
                e.store_as(dst, x.lhs.ty, .{ .a = tmp }, hir.is_volatile(x.lhs));
            } else {
                e.store_as(dst, x.lhs.ty, exprs.emit(e, x.rhs), hir.is_volatile(x.lhs));
            }
        },
        .compound_assign => |x| { // 经 *volatile 的：一次 volatile 的读、一次 volatile 的写（同 C 的 v |= m）
            const dst = exprs.place(e, x.lhs);
            const vol = hir.is_volatile(x.lhs);
            const cur = e.load_as(dst, x.lhs.ty, vol);
            const rhs = exprs.emit(e, x.rhs);
            e.store_as(dst, x.lhs.ty, .{ .a = exprs.binop(e, x.op, x.lhs.ty, cur.a.!, rhs.a.!, x.rhs.ty, s.span) }, vol);
        },
        .block => |blk| block(e, blk),
        .if_ => |x| {
            const cv = exprs.value(e, x.cond).a;
            const then = e.new_block("if.then");
            const end = e.new_block("if.end");
            const els = if (x.otherwise != null) e.new_block("if.else") else end;
            _ = coverage.cond_br(e, cv.!, then, els, x.cond);
            e.at_end(then);
            coverage.count_at(e, x.then, x.then.span);
            stmt_scoped(e, x.then);
            if (!e.terminated()) e.br(end);
            if (x.otherwise) |o| {
                e.at_end(els);
                coverage.count_at(e, o, o.span);
                stmt_scoped(e, o);
                if (!e.terminated()) e.br(end);
            }
            e.at_end(end);
            debug.artificial(e);
        },
        .while_ => |w| while_stmt(e, w),
        .break_ => |x| jump(e, x.target, true),
        .continue_ => |w| jump(e, w, false),
        .return_ => |r| {
            coverage.exit(e);
            return_stmt(e, s, r);
        },
        .scope_exit => |x| e.cleanups.push(e.a, x).!,
        .unreachable_ => {
            coverage.exit(e);
            if (e.opts.checks) e.panic("reached unreachable code", s.span);
            _ = e.api.build_unreachable(e.b);
        },
        .switch_ => |sw| switch_stmt(e, s.span, sw),
        .same_len => |x| {
            if (!e.opts.checks) return;
            const a = exprs.value(e, x.a).a.!;
            const b = exprs.value(e, x.b).a.!;
            same_len(e, a, b, s.span);
        },
        .err_trace => |begin| err_trace(e, begin, s.span),
        .yield_ => |y| {
            coverage.exit(e); // 后面的只在被恢复时跑
            coro.yield_value(e, s, y);
        },
    }
}

pub fn same_len(e: *Emitter, a: *llvm.Value, b: *llvm.Value, span: Span) void {
    e.require(e.api.build_i_cmp(e.b, .eq, a, b, ""), || => {
        const p = e.ptr_t();
        const f = e.runtime("bs_panic_same_len", e.void_t(), &.{ e.usize_t(), e.usize_t(), p, e.int_t(32) }, true);
        _ = e.call_rt(f, &.{ a, b, e.file_name(span), e.i32_const(e.line(span)) });
    });
}

pub fn err_trace(e: *Emitter, begin: bool, span: Span) void {
    // 错误返回追踪（debug 档）：bs_err_trace(begin, 文件, 行, 函数名)
    if (!e.opts.checks) return;
    const p = e.ptr_t();
    const f = e.runtime("bs_err_trace", e.void_t(), &.{ e.int_t(1), p, e.int_t(32), p }, false);
    e.zext_param(f.func, 0);
    const call = e.call_rt(f, &.{ e.bool_const(begin), e.file_name(span), e.i32_const(e.line(span)), e.string_global(e.cur.!.display) });
    e.zext_arg(call, 0);
}

fn while_stmt(e: *Emitter, w: *hir.While) void {
    // @float_mode 写在循环上：只管这个循环里的浮点运算（出来以后照函数的）
    const outer_fast = e.fast;
    if (w.float_mode != 0) e.fast = w.float_mode == 1;
    // @vectorize(.independent) 的访问组要 distinct 的元数据节点，llvm-c 造不出来：归 C++ 的薄层（只是给优化器的提示，没有也对）
    const md = loop_md(e, w);
    const cond = e.new_block(if (w.once) "block" else "while.cond");
    const body = e.new_block("while.body");
    const cont = if (w.cont != null) e.new_block("while.cont") else cond;
    const end = e.new_block("while.end");
    e.br(cond);
    e.at_end(cond);
    if (w.cond) |cx| {
        _ = coverage.cond_br(e, exprs.value(e, cx).a.!, body, end, cx);
    } else {
        e.br(body);
    }
    e.at_end(body);
    e.loops.push(e.a, .{ .w, .brk = end, .cont = if (w.once) end else cont, .depth = e.scopes.items.len }).!;
    if (w.body) |b| {
        coverage.count_at(e, b, b.span);
        stmt_scoped(e, b);
    }
    if (!e.terminated()) {
        const back = e.api.build_br(e.b, if (w.once) end else cont);
        if (md != null and w.cont == null and !w.once) set_loop(e, back, md.!); // 回到开头的那条边
    }
    if (w.cont) |cs| {
        e.at_end(cont);
        coverage.count_at(e, cs, cs.span);
        stmt_scoped(e, cs);
        if (!e.terminated()) {
            const back = e.api.build_br(e.b, cond);
            if (md != null) set_loop(e, back, md);
        }
    }
    _ = e.loops.pop();
    e.at_end(end);
    debug.artificial(e);
    e.fast = outer_fast;
}

fn set_loop(e: *Emitter, br: *llvm.Value, md: *llvm.Metadata) void {
    const kind = "llvm.loop";
    e.api.set_metadata(br, e.api.get_md_kind_id_in_context(e.ctx, kind.ptr, kind.len as u32), e.api.metadata_as_value(e.ctx, md));
}

// 循环属性的 llvm.loop 元数据（同 clang 的 #pragma clang loop）；没写属性是空。第 0 个操作数指回自己（先放一个临时的，造好再换）
fn loop_md(e: *Emitter, w: *hir.While) ?*llvm.Metadata {
    if (w.unroll == 0 and w.vectorize < 0) return null;
    const api = e.api;
    var ops: [5]?*llvm.Metadata = undefined;
    var n: usize = 1;
    if (w.unroll == -1) {
        ops[n] = md_pair(e, "llvm.loop.unroll.full", null);
        n += 1;
    } else if (w.unroll == 1) {
        ops[n] = md_pair(e, "llvm.loop.unroll.disable", null);
        n += 1;
    } else if (w.unroll > 1) {
        ops[n] = md_pair(e, "llvm.loop.unroll.count", e.i32_const(w.unroll as u32));
        n += 1;
    }
    if (w.vectorize == 0) {
        ops[n] = md_pair(e, "llvm.loop.vectorize.width", e.i32_const(1));
        ops[n + 1] = md_pair(e, "llvm.loop.interleave.count", e.i32_const(1));
        n += 2;
    } else if (w.vectorize == 1) {
        ops[n] = md_pair(e, "llvm.loop.vectorize.enable", e.bool_const(true));
        n += 1;
        if (w.vector_width != 0) {
            ops[n] = md_pair(e, "llvm.loop.vectorize.width", e.i32_const(w.vector_width));
            n += 1;
        }
    }
    const tmp = api.temporary_md_node(e.ctx, null, 0);
    ops[0] = tmp;
    const md = api.md_node_in_context2(e.ctx, &ops, n);
    api.metadata_replace_all_uses_with(tmp, md);
    return md;
}

// !{!"名字"} 或 !{!"名字", 值}
fn md_pair(e: *Emitter, name: []const u8, v: ?*llvm.Value) *llvm.Metadata {
    var ops = [_]?*llvm.Metadata{ e.api.md_string_in_context2(e.ctx, name.ptr, name.len), null };
    if (v != null) ops[1] = e.api.value_as_metadata(v);
    return e.api.md_node_in_context2(e.ctx, &ops, if (v != null) 2 else 1);
}

fn jump(e: *Emitter, target: *hir.While, is_break: bool) void {
    coverage.exit(e);
    var i = e.loops.items.len;
    while (i > 0) {
        i -= 1;
        const l = e.loops.items[i];
        if (l.w != target) continue;
        run_cleanups(e, l.depth, .no);
        if (!e.terminated()) e.br(if (is_break) l.brk else l.cont);
        return;
    }
}

fn return_stmt(e: *Emitter, s: *hir.Stmt, r: hir.Return) void {
    const f = e.cur.!;
    if (r.value) |x| {
        const tail = switch (x.data) {
            .call => |cl| cl.tail,
            .call_value => |cl| cl.tail,
            else => false,
        };
        if (tail) {
            tail_return(e, x);
            return;
        }
    }
    // 返回值先算好，再跑 清理操作。任务的结果写进 promise 的第 0 个字段
    const task = e.coro != null and e.coro.!.task != null;
    const out = coro.result_slot(e);
    var v: Val = .{};
    if (r.value) |x| {
        if (e.cat(x.ty) == .aggregate) exprs.emit_into(e, x, out.!) else v = exprs.emit(e, x);
        if (task and e.cat(x.ty) != .aggregate) e.store(out.!, x.ty, v);
    }
    const rt = f.ty.!.data.function.ret;
    run_cleanups(e, 0, r.errors);
    if (e.terminated()) return;
    // 返回的表达式走不到后面（noreturn 的调用、break）：生成在没有前驱的块里，值用 poison 占位
    if (v.a == null and (e.cat(rt) == .scalar or e.cat(rt) == .pair)) v = exprs.poison(e, rt);
    if (e.coro != null) { // 协程的 return：最后一次挂起（任务转去跑等它的）
        debug.at(e, s.span);
        coro.final(e);
        return;
    }
    return_value(e, rt, v);
}

pub fn return_value(e: *Emitter, rt: *types.Type, v: Val) void {
    switch (e.cat(rt)) {
        .scalar => _ = e.api.build_ret(e.b, v.a),
        .pair => {
            var agg = e.api.get_poison(e.pair_val_t(rt));
            agg = e.api.build_insert_value(e.b, agg, v.a, 0, "");
            agg = e.api.build_insert_value(e.b, agg, v.b, 1, "");
            _ = e.api.build_ret(e.b, agg);
        },
        else => _ = e.api.build_ret_void(e.b),
    }
}

// return #tail f(x) / p(x)：musttail，调用后面紧跟 ret 它的结果（原型一样 是检查时查过的）；
// 成对的结果拆开的那几条（extractvalue）删掉：直接把调用的结果原样返回
fn tail_return(e: *Emitter, x: *hir.Expr) void {
    e.last_call = null;
    _ = exprs.emit(e, x);
    const ci = e.last_call.!;
    e.api.set_tail_call_kind(ci, .must_tail);
    const bb = e.api.get_instruction_parent(ci).!;
    while (e.api.get_last_instruction(bb)) |last| {
        if (last == ci) break;
        e.api.instruction_erase_from_parent(last);
    }
    e.at_end(bb);
    if (e.api.get_type_kind(e.api.type_of(ci)) == .void) _ = e.api.build_ret_void(e.b) else _ = e.api.build_ret(e.b, ci);
}

// switch 的大区间：在默认分支里按顺序比
const BigRange = struct { bb: *llvm.BasicBlock, r: hir.Range, hint: hir.Hint };

// 分支的 #branch_hint 换成 switch 的权重：同 clang 的 getLikelihoodWeights（likely 2000、不标的 1、unlikely / cold 0）
fn hint_weight(h: hir.Hint) u32 {
    return switch (h) {
        .likely => 2000,
        .none, .unpredictable => 1,
        .unlikely, .cold => 0,
    };
}

// HIR 和 BIR 共用相同的分派规则。调用方准备好目标块，这里只写分支，不生成分支体。
// 小区间展开成常量，大区间仅在常量都没命中时比较上下界。
pub fn switch_dispatch(e: *Emitter, key: *llvm.Value, ty: *types.Type, cases: []const $Case, targets: []const *llvm.BasicBlock, dflt: *llvm.BasicBlock, has_else: bool, fallback_hint: hir.Hint) void {
    const kt = e.api.type_of(key);
    const it = types.int_repr(ty);
    const sg = it != null and it.!.data.int.is_signed;
    const inst = e.api.build_switch(e.b, key, dflt, cases.len as u32);
    var big: List(BigRange) = .{};
    // 分支标了提示：每个去处一个权重（默认分支在前；没有 else 时默认分支走不到，算 0）
    var hinted = fallback_hint != .none;
    for cs in cases { hinted = hinted or cs.hint != .none; }
    var unpredictable = fallback_hint == .unpredictable;
    const dflt_w: u32 = if (has_else) hint_weight(fallback_hint) else 0;
    var weights: List(u32) = .{};
    weights.push(e.a, dflt_w).!;
    for cs, i in cases, [0..) {
        const bb = targets[i];
        const w = hint_weight(cs.hint);
        if (cs.hint == .unpredictable) unpredictable = true;
        for v in cs.values {
            e.api.add_case(inst, e.int_const(kt, v), bb);
            weights.push(e.a, w).!;
        }
        for name in cs.errors {
            e.api.add_case(inst, e.api.const_int(kt, e.error_code(name), 0), bb);
            weights.push(e.a, w).!;
        }
        for r in cs.ranges {
            // i512 的闭区间可能横跨整个有符号域，差值回绕为负时一定是大区间。
            const distance = r.hi -% r.lo;
            if (distance < 0 or distance >= 64) {
                big.push(e.a, .{ .bb, .r, .hint = cs.hint }).!;
                continue;
            }
            var v = r.lo;
            while (true) {
                e.api.add_case(inst, e.int_const(kt, v), bb);
                weights.push(e.a, w).!;
                if (v == r.hi) break;
                v += 1;
            }
        }
    }
    if (hinted) e.branch_weights(inst, weights.items);
    if (unpredictable) e.mark_unpredictable(inst);
    if (big.items.len == 0) { weights.deinit(e.a); big.deinit(e.a); return; };
    const first = e.new_block("switch.range");
    e.api.set_successor(inst, 0, first);
    e.at_end(first);
    for x, i in big.items, [0..) {
        const lo = e.api.build_i_cmp(e.b, if (sg) .sge else .uge, key, e.int_const(kt, x.r.lo), "");
        const hi = e.api.build_i_cmp(e.b, if (sg) .sle else .ule, key, e.int_const(kt, x.r.hi), "");
        const next = if (i + 1 == big.items.len) dflt else e.new_block("switch.range");
        const br = e.cond_br(e.api.build_and(e.b, lo, hi, ""), x.bb, next);
        if (hinted) e.branch_weights(br, &.{ hint_weight(x.hint), dflt_w });
        if (next != dflt) e.at_end(next);
    }
    weights.deinit(e.a);
    big.deinit(e.a);
}

pub fn missing_case(e: *Emitter, span: Span) void {
    if (e.opts.checks) e.panic("switch got a value it doesn't handle (an enum or union holding a value that isn't one of its members)", span);
    _ = e.api.build_unreachable(e.b);
}

fn switch_stmt(e: *Emitter, span: Span, sw: hir.Switch) void {
    const key = exprs.value(e, sw.subject).a.!;
    const dflt = e.new_block("switch.default");
    const end = e.new_block("switch.end");
    const targets = mem.alloc(e.a, *llvm.BasicBlock, sw.cases.len).!;
    for *bb in targets { bb.* = e.new_block("switch.case"); }
    switch_dispatch(e, key, sw.subject.ty, sw.cases, targets, dflt, sw.otherwise != null, sw.otherwise_hint);
    for cs, i in sw.cases, [0..) {
        e.at_end(targets[i]);
        if (cs.body) |b| {
            coverage.count_at(e, b, b.span);
            stmt_scoped(e, b);
        }
        if (!e.terminated()) e.br(end);
    }
    e.at_end(dflt);
    if (sw.otherwise) |o| {
        coverage.count_at(e, o, o.span);
        stmt_scoped(e, o);
        if (!e.terminated()) e.br(end);
    } else missing_case(e, span);
    e.at_end(end);
    debug.artificial(e);
    mem.free(e.a, targets);
}
