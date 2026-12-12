//*
协程（async fn，syntax.md 第 19.1 节；照 C++ emit_ir.cpp 的“生成器”一节）：LLVM 的协程 pass、switch 降级（llvm.md 第 2 节）。
帧的内存从 std.core.co 的 frame_alloc / frame_free 来（检查器记在 World 里）；promise 是放 yield 出的值（生成器）或 Promise 结构体
（任务、流：字段 0 是结果、字段 1 是等它的协程）的栈槽，消费方经 #coro_promise 读。返回类型（co.Gen(T) / co.Task(T)）的第一个字段放句柄，经 sret 返回。
await 是对称转移：挂起以后转去跑子任务，子任务做完转回来（两个小函数 co.await.* / co.final.*，内联掉）。
*//

import std.core.fmt;
import ..sema.hir;
import ..sema.types;
import .llvm;
import .emit.{Emitter, Val};
import .exprs;
import .stmts;
import .debug;

const Type = types.Type;

// 正在生成的协程
pub const Coro = struct {
    id: *llvm.Value,
    hdl: *llvm.Value,
    promise: *llvm.Value,
    cleanup: *llvm.BasicBlock,
    ret: *llvm.BasicBlock,
    task: ?*Type, // 任务 / 流：Promise 结构体（生成器是空）
    final_bb: ?*llvm.BasicBlock = null, // 唯一的 final 让出点所在的块
};

const fn_index: u32 = ~(0 as u32); // LLVMAttributeFunctionIndex

fn frame_call(e: *Emitter, f: *hir.Function, args: []const ?*llvm.Value) *llvm.Value {
    const info = e.declare(f);
    return e.api.build_call2(e.b, info.ty, info.func, #const_cast(args.ptr), args.len as u32, "");
}

fn coro_size(e: *Emitter) *llvm.Value {
    return e.call_intrinsic("llvm.coro.size", &.{e.usize_t()}, &.{});
}

// 入口：coro.id、按需分配帧、coro.begin，句柄写进返回值；清理和返回的两个块先造好（之后的让出点跳过去）
pub fn begin(e: *Emitter, f: *hir.Function) void {
    const api = e.api;
    const func = e.func.?;
    e.fn_attr(func, "presplitcoroutine");
    const null_ = e.null_ptr();
    const task = f.promise;
    const promise = e.new_slot(task orelse f.yields.?, "promise");
    const entry = api.get_insert_block(e.b);
    const alloc = e.new_block("coro.alloc");
    const start = e.new_block("coro.begin");
    const cleanup = e.new_block("coro.cleanup");
    const ret = e.new_block("coro.ret");
    const id = e.call_intrinsic("llvm.coro.id", &.{}, &.{ e.i32_const(16), promise, null_, null_ }); // 分配器给的对齐（16，同 clang）
    e.cond_br(e.call_intrinsic("llvm.coro.alloc", &.{}, &.{id}), alloc, start);
    e.at_end(alloc);
    const mem = frame_call(e, e.w.frame_alloc.?, &.{coro_size(e)});
    e.br(start);
    e.at_end(start);
    const frame = e.phi(e.ptr_t(), &.{ null_, mem }, &.{ entry, alloc });
    const hdl = e.call_intrinsic("llvm.coro.begin", &.{}, &.{ id, frame });
    const gt = f.ty.?.data.function.ret; // co.Gen(T) / co.Task(T)：第一个字段放句柄（检查时查过），经 sret 返回
    if (e.sret) |out| _ = api.build_store(e.b, hdl, api.build_struct_gep2(e.b, e.struct_type(gt), out, e.field_slot(gt, 0), ""));
    if (task) |t| _ = api.build_store(e.b, null_, api.build_struct_gep2(e.b, e.struct_type(t), promise, e.field_slot(t, 1), "")); // 还没人等它
    // 清理：还帧（带着大小，同 clang 的 operator delete(p, size)），标成死了，结束
    const do_free = e.new_block("coro.free");
    const dead = e.new_block("coro.dead");
    e.at_end(cleanup);
    const fm = e.call_intrinsic("llvm.coro.free", &.{}, &.{ id, hdl });
    e.cond_br(api.build_is_not_null(e.b, fm, ""), do_free, dead);
    e.at_end(do_free);
    _ = frame_call(e, e.w.frame_free.?, &.{ fm, coro_size(e) });
    e.br(dead);
    e.at_end(dead);
    _ = e.call_intrinsic("llvm.coro.dead", &.{}, &.{hdl});
    e.br(ret);
    e.at_end(ret);
    _ = e.call_intrinsic("llvm.coro.end", &.{}, &.{ null_, e.bool_const(false), api.const_null(api.token_type_in_context(e.ctx)) });
    if (e.sret != null) _ = api.build_ret_void(e.b) else _ = api.build_ret(e.b, hdl);
    e.at_end(start);
    e.coro = .{ .id, .hdl, .promise, .cleanup, .ret, .task };
}

// 让出：coro.suspend 的结果 0 → 接着跑，1 → 被销毁（先跑这里登记着的 defer，再还帧），别的 → 挂起（回调用方）。
// 恢复那路标成热的（1 : 1000 : 1，llvm.md 第 2 节踩过：不标的话让出点后面都算冷代码）。最后一次（final）被销毁时直接还帧。
// wrapper 不为空时是对称转移：挂起以后调 wrapper(awaiter, 自己)，再尾调它返回的那个协程的 resume；
// may_skip：wrapper 是 awaiter 的 await_suspend(awaiter, 自己) bool，返回 false 就不挂起、直接接着跑
pub fn suspend(e: *Emitter, last: bool, via: ?*llvm.Value, awaiter: ?*llvm.Value, may_skip: bool) void {
    const api = e.api;
    const c = e.coro.?;
    const save = e.call_intrinsic("llvm.coro.save", &.{}, &.{e.null_ptr()});
    const resume = if (last) c.cleanup else e.new_block("coro.resume");
    if (via) |w| {
        if (may_skip) {
            const go = e.call_intrinsic("llvm.coro.await.suspend.bool", &.{}, &.{ awaiter, c.hdl, w });
            const real = e.new_block("coro.suspend");
            e.cond_br(go, real, resume);
            e.at_end(real);
        } else {
            _ = e.call_intrinsic("llvm.coro.await.suspend.handle", &.{}, &.{ awaiter, c.hdl, w });
        }
    }
    const s = e.call_intrinsic("llvm.coro.suspend", &.{}, &.{ save, e.bool_const(last) });
    const destroy = if (last) c.cleanup else e.new_block("coro.destroy");
    const sw = api.build_switch(e.b, s, c.ret, 2);
    api.add_case(sw, api.const_int(e.int_t(8), 0, 0), resume);
    api.add_case(sw, api.const_int(e.int_t(8), 1, 0), destroy);
    branch_weights(e, sw, &.{ 1, 1000, 1 });
    if (last) return;
    e.at_end(destroy);
    stmts.run_defers(e, 0, .ok, null);
    if (!e.terminated()) e.br(c.cleanup);
    e.at_end(resume);
}

// !prof !{"branch_weights", …}
fn branch_weights(e: *Emitter, inst: *llvm.Value, ws: []const u32) void {
    const api = e.api;
    var ops: [8]?*llvm.Metadata = undefined;
    const tag = "branch_weights";
    ops[0] = api.md_string_in_context2(e.ctx, tag.ptr, tag.len);
    for (ws, 0..) |w, i| ops[i + 1] = api.value_as_metadata(e.i32_const(w));
    const md = api.md_node_in_context2(e.ctx, &ops, ws.len + 1);
    const prof = "prof";
    api.set_metadata(inst, api.get_md_kind_id_in_context(e.ctx, prof.ptr, prof.len as u32), api.metadata_as_value(e.ctx, md));
}

// 最后一次挂起：任务转去跑等它的协程（没人等就回到 resume 它的人），生成器直接挂起。
// LLVM 要整个协程只有一个 final 的让出点：各处的 return 和走到末尾都跳到同一个块（第一次用到时造）
pub fn final(e: *Emitter) void {
    if (e.coro.?.final_bb == null) {
        const here = e.api.get_insert_block(e.b);
        const bb = e.new_block("coro.final");
        e.coro.?.final_bb = bb;
        e.at_end(bb);
        const c = e.coro.?;
        if (c.task) |t| suspend(e, true, wrapper(e, t, true), c.promise, false) else suspend(e, true, null, null, false);
        if (here) |h| e.at_end(h);
    }
    e.br(e.coro.?.final_bb.?);
}

// 对称转移用的两个小函数（每种 promise 一对，内联掉）：
//   await(子任务, 自己)：把自己记进子任务的 promise（做完转回来），返回子任务（马上转去跑它）
//   final(_, 自己)：返回等自己的协程，没有就返回 noop 协程
fn wrapper(e: *Emitter, pt: *Type, is_final: bool) *llvm.Value {
    const api = e.api;
    const cache = if (is_final) &e.final_wrappers else &e.await_wrappers;
    if (cache.get(pt)) |f| return f;
    var ps = [_]?*llvm.Type{ e.ptr_t(), e.ptr_t() };
    const fty = api.function_type(e.ptr_t(), &ps, 2, 0);
    const name = fmt.alloc_print(e.names.allocator(), $"{if (is_final) "co.final." else "co.await."}{pt.data.struct_.named.name}").!;
    const f = api.add_function(e.m, e.z(name), fty);
    api.set_linkage(f, .internal);
    e.fn_attr(f, "alwaysinline");
    e.fn_attr(f, "nounwind");
    cache.put(e.a, pt, f).!;
    const here = api.get_insert_block(e.b);
    const loc = if (e.dbg != null) api.get_current_debug_location2(e.b) else null;
    debug.no_location(e);
    e.at_end(api.append_basic_block_in_context(e.ctx, f, "entry"));
    const lt = e.struct_type(pt);
    const al = e.i32_const(e.align_of(pt));
    if (!is_final) {
        const child = api.get_param(f, 0);
        const p = e.call_intrinsic("llvm.coro.promise", &.{}, &.{ child, al, e.bool_const(false) });
        _ = api.build_store(e.b, api.get_param(f, 1), api.build_struct_gep2(e.b, lt, p, e.field_slot(pt, 1), ""));
        _ = api.build_ret(e.b, child);
    } else {
        const p = e.call_intrinsic("llvm.coro.promise", &.{}, &.{ api.get_param(f, 1), al, e.bool_const(false) });
        const waiter = api.build_load2(e.b, e.ptr_t(), api.build_struct_gep2(e.b, lt, p, e.field_slot(pt, 1), ""), "");
        const noop = e.call_intrinsic("llvm.coro.noop", &.{}, &.{});
        _ = api.build_ret(e.b, api.build_select(e.b, api.build_is_not_null(e.b, waiter, ""), waiter, noop, ""));
    }
    if (here) |h| e.at_end(h);
    if (loc != null) api.set_current_debug_location2(e.b, loc);
    return f;
}

// await t：对称转移去跑 t，t 做完时转回来；取结果、放掉 t 的帧。紧跟着调用就 await 的（await f(x)），
// 调用处标 coro_elide_safe：t 的帧放进自己的帧（llvm.md 第 2 节验证过：每次 0 个分配）
pub fn await_task(e: *Emitter, x: *hir.Expr, aw: *hir.Await) Val {
    const api = e.api;
    if (aw.suspend) |s| { // await 一个 awaiter 的挂起点：await_suspend 的 IR 签名就是 i1 (ptr, ptr)，直接当 wrapper
        const self = exprs.value(e, aw.task).a;
        debug.at(e, x.span);
        suspend(e, false, e.declare(s).func, self, true);
        return .{};
    }
    e.last_call = null;
    const t = exprs.emit(e, aw.task);
    if (aw.task.data == .call) {
        const callee = aw.task.data.call.callee;
        if ((callee.yields != null or callee.promise != null) and e.last_call != null) api.add_call_site_attribute(e.last_call.?, fn_index, e.enum_attr("coro_elide_safe"));
    }
    const tt = aw.task.ty;
    const child = api.build_load2(e.b, e.ptr_t(), api.build_struct_gep2(e.b, e.struct_type(tt), t.a, e.field_slot(tt, 0), ""), "");
    debug.at(e, x.span);
    const pt = aw.promise.?;
    suspend(e, false, wrapper(e, pt, false), child, false);
    if (aw.resume_only) return .{}; // for await：流 yield 了或者做完了，接下来的由展开的代码看
    const p = e.call_intrinsic("llvm.coro.promise", &.{}, &.{ child, e.i32_const(e.align_of(pt)), e.bool_const(false) });
    const res = api.build_struct_gep2(e.b, e.struct_type(pt), p, e.field_slot(pt, 0), "");
    var r = Val{};
    switch (e.cat(x.ty)) {
        .aggregate => { // 放掉帧之前拷出来
            const slot = e.new_slot(x.ty, "await");
            e.store(slot, x.ty, .{ .a = res });
            r = .{ .a = slot };
        },
        .none => {},
        else => r = e.load(res, x.ty),
    }
    _ = e.call_intrinsic("llvm.coro.destroy", &.{}, &.{child});
    return r;
}

// 协程里的 return：值写进 promise 的第 0 个字段（任务、流）或者 sret；跑完 defer 走最后一次挂起
pub fn result_slot(e: *Emitter) ?*llvm.Value {
    const c = e.coro orelse return e.sret;
    const t = c.task orelse return e.sret;
    return e.api.build_struct_gep2(e.b, e.struct_type(t), c.promise, e.field_slot(t, 0), "");
}

// yield：值写进 promise（流写进第 0 个字段、对称转移回等它的；生成器写进 promise、回到 resume 它的）
pub fn yield_value(e: *Emitter, s: *hir.Stmt, y: *hir.Expr) void {
    const c = e.coro.?;
    const out = if (c.task) |t| e.api.build_struct_gep2(e.b, e.struct_type(t), c.promise, e.field_slot(t, 0), "") else c.promise;
    if (e.cat(y.ty) == .aggregate) exprs.emit_into(e, y, out) else e.store(out, y.ty, exprs.emit(e, y));
    debug.at(e, s.span);
    if (c.task) |t| suspend(e, false, wrapper(e, t, true), c.promise, false) else suspend(e, false, null, null, false);
}
