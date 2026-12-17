//*
无栈协程（async fn、生成器，syntax.md 第 19.1 节）：前端自己拆成状态机（用户 2026-12-13 定，取代 LLVM 的协程 pass；plan.md“无栈协程改成前端自己降级”）。
一个协程 f 生成两个函数：
- 恢复函数 f.resume(帧, 模式)：体照常生成，让出点是一个占位的 switch（0 → 接着跑，1 → 被销毁）；生成完拆：跨块的值和 phi 降成栈槽（同 LLVM 的 reg2mem），
  栈槽全挪进帧（帧是一块按偏移排的内存，大小编译期就知道），占位的 switch 换成“记下状态号、返回”（或者 musttail 转去跑等着的那个），
  入口加一个按 状态号 × 2 + 模式 分派的 switch。模式 0 是恢复、1 是销毁（跑那个让出点登记着的 清理操作、还帧）。
- 入口 f(参数)（ramp）：要一块帧（std.core.co 的 frame_alloc，大小是常量）、填头和参数、句柄写进返回的 co.Gen / co.Task，不跑体（第一次恢复才跑）。
帧的头和 LLVM 的 switch 降级一样（#coro_resume / #coro_done / #coro_promise / #coro_destroy 只认它，std.core.co、io 不用改）：
  0：恢复函数（做完了是 null）  8：销毁用的函数（同一个，模式 1）  16：状态号（u32）  promise 在 num.next_multiple_of(24, T 的对齐)，后面是参数和局部变量。
await 是对称转移：挂起以后 musttail 调子任务的恢复函数，子任务做完同样转回来（两个小函数 co.await.* / co.final.*）。
经指针的 musttail 做不了的目标（Target.indirect_musttail 是 false：ppc64le 的 ELFv2 调完要恢复 TOC）上改成蹦床：恢复函数返回接下来要跑的帧
（没有是 null），#coro_resume 循环着跑到没有为止——一长串同步做完的 await 照样不长栈（同 clang 在这样的目标上不加 musttail，但它会长栈）。
*//

import std.core.fmt;
import std.core.mem;
import std.core.num;
import std.diag.{CoroHeader};
import std.core.collections.{List, HashMap};
import ..sema.hir;
import ..sema.types;
import .llvm;
import .emit.{Emitter, Val, FnInfo};
import .exprs;
import .stmts;
import .debug;
import .coverage;

const Type = types.Type;

// 和运行时共用定宽帧头。32 位目标的函数地址也占 8 字节槽，交叉编译时布局不随宿主变化。
const resume_at: u64 = #offset_of(CoroHeader, "resume");
const destroy_at: u64 = #offset_of(CoroHeader, "destroy");
const state_at: u64 = #offset_of(CoroHeader, "state");
const waiter_at_at: u64 = #offset_of(CoroHeader, "waiter_at");
const header_size: u64 = #size_of(CoroHeader);
const frame_align: u32 = 16; // frame_alloc 给的对齐；比它大的栈槽按它排（自己定的：@align(64) 的局部变量在协程里只到 16）

// promise 在帧里的偏移（#coro_promise(h, T) 也按它算）
pub fn promise_offset(e: *Emitter, t: *Type) u64 {
    return num.next_multiple_of(header_size, e.align_of(t));
}

// 一个让出点：拆的时候把占位的 switch（term）换掉；next 是对称转移要转去跑的协程
const Point = struct {
    term: *llvm.Value,
    resume_bb: ?*llvm.BasicBlock, // 最后一次的没有（不会再恢复）
    destroy_bb: *llvm.BasicBlock,
    next: ?*llvm.Value,
};

// 正在生成的协程
pub const Coro = struct {
    frame: *llvm.Value, // 恢复函数的第一个参数
    promise: *llvm.Value, // 帧里 promise 的地址
    task: ?*Type, // 任务 / 流：Promise 结构体（生成器是空）
    start: *llvm.BasicBlock, // 体的开头（第一次恢复跳到这）
    cleanup: *llvm.BasicBlock, // 还帧
    placeholder: *llvm.BasicBlock, // 占位 switch 的默认目标（拆完删掉）
    size: *llvm.Value, // 帧的大小（拆完填进它的初值）
    points: List(Point) = .{},
    final_bb: ?*llvm.BasicBlock = null, // 唯一的最后一次让出点所在的块
};

// 恢复函数的类型：void (ptr 帧, i32 模式)；蹦床的目标上返回接下来要跑的帧（ptr，没有是 null）
fn resume_type(e: *Emitter) *llvm.Type {
    var ps = [_]?*llvm.Type{ e.ptr_t(), e.int_t(32) };
    return e.api.function_type(if (trampoline(e)) e.ptr_t() else e.void_t(), &ps, 2, 0);
}

// 对称转移做不成跳转、改用蹦床的目标（见文件开头）
fn trampoline(e: *Emitter) bool {
    return !e.opts.platform.indirect_musttail();
}

// 恢复函数返回、没有接下来要跑的
// 当前线程正在跑的协程的帧（运行时的 bs_coro_current，线程局部）：每次进恢复函数记下、回到调用方（ret_none）清掉；
// panic / 崩溃时运行时从它沿等待者的链往上，打出“异步的调用栈”。裸机和 GPU 没有线程局部的变量，不记；热重载（run --hot）的构建也不记：补丁是 DLL，DLL 不能引用 exe 的线程局部变量（装补丁报 126，同 hot_tls 的做法要另配取地址函数，这里不值得）
fn current_slot(e: *Emitter) ?*llvm.Value {
    if (e.opts.platform.is_bare() or e.opts.platform.is_gpu() or e.opts.hot or e.opts.all_external) return null; // all_external：测试里的 LLJIT（线程局部的全局变量它在 Windows 上建不了，崩在 orc 里）
    const api = e.api;
    if (api.get_named_global(e.m, "bs_coro_current")) |g| return g;
    const g = api.add_global(e.m, e.ptr_t(), "bs_coro_current");
    api.set_thread_local(g, 1);
    // COFF 的 ThinLTO 会把弱 TLS 定义和运行时的强定义一起交给链接器。
    // Windows 宿主固定由 basalt_rt.c 提供存储，协程模块只引用同一份线程局部变量。
    if (e.opts.platform.is_windows()) return g;
    // 弱定义：运行时（basalt_rt.c）里有同名的强定义，链接时用它；没带运行时那份的目标（安卓的 CI 上链接报 undefined symbol）也有定义
    api.set_initializer(g, e.null_ptr());
    api.set_linkage(g, .weak_any);
    return g;
}

fn set_current(e: *Emitter, frame: ?*llvm.Value) void {
    const g = current_slot(e);
    if (g == null) return;
    _ = e.api.build_store(e.b, frame orelse e.null_ptr(), g);
}

fn ret_none(e: *Emitter) void {
    set_current(e, null);
    if (trampoline(e)) _ = e.api.build_ret(e.b, e.null_ptr()) else _ = e.api.build_ret_void(e.b);
}

fn frame_call(e: *Emitter, f: *hir.Function, args: []const ?*llvm.Value) *llvm.Value {
    const info = e.declare(f);
    const ci = e.api.build_call2(e.b, info.ty, info.func, #const_cast(args.ptr), args.len as u32, "");
    if (info.sret) e.mark_sret(ci, f.ty.!.data.function.ret);
    return ci;
}

// p + off（按字节）
fn at(e: *Emitter, p: *llvm.Value, off: u64) *llvm.Value {
    if (off == 0) return p;
    var idx = [_]?*llvm.Value{e.api.const_int(e.int_t(64), off, 0)};
    return e.api.build_in_bounds_gep2(e.b, e.int_t(8), p, &idx, 1, "");
}

// 生成一个协程：恢复函数（体、拆）和入口
pub fn define(e: *Emitter, f: *hir.Function) void {
    const api = e.api;
    const info = e.declare(f).*;
    const rf = api.add_function(e.m, e.z(fmt.alloc_print(e.names.allocator(), $"{f.symbol}.resume").!), resume_type(e));
    e.common_attrs(rf);
    api.set_linkage(rf, .internal);
    if (f.target_features.len != 0) e.str_attr(rf, "target-features", f.target_features);
    e.func = rf;
    e.cur = f;
    e.at_end(e.new_block("entry"));
    debug.no_location(e);
    e.alloca_point = api.build_alloca(e.b, e.int_t(8), "alloca.point"); // 栈槽都插在它前面（拆的时候挪进帧）
    debug.function(e, f, false);
    e.sret = null;
    const frame = api.get_param(rf, 0);
    const pt = f.promise orelse f.yields.!;
    const size = api.add_global(e.m, e.usize_t(), e.z(fmt.alloc_print(e.names.allocator(), $"{f.symbol}.frame_size").!));
    api.set_linkage(size, .internal);
    api.set_global_constant(size, 1);
    e.coro = .{ .frame, .promise = at(e, frame, promise_offset(e, pt)), .task = f.promise, .start = e.new_block("coro.start"), .cleanup = e.new_block("coro.cleanup"), .placeholder = e.new_block("coro.placeholder"), .size };
    const c = &e.coro.!;
    e.at_end(c.cleanup); // 还帧（带着大小，同 clang 的 operator delete(p, size)）
    debug.at(e, .{}); // 编译器生成的清理调用用第 0 行，ThinLTO 内联时需要所属的作用域。
    _ = frame_call(e, e.w.frame_free.!, &.{ frame, api.build_load2(e.b, e.usize_t(), size, "") });
    ret_none(e);
    e.at_end(c.placeholder);
    ret_none(e);
    e.at_end(api.get_entry_basic_block(rf).!);
    e.fast = f.fast_math orelse false;
    // 参数：栈槽（拆完在帧里），入口往那里写；体里和局部变量一样用
    var params: List(?*llvm.Value) = .{};
    for p, i in f.params, [0..) {
        if (e.cat(p.ty) == .none) {
            params.push(e.a, null).!;
            continue;
        }
        const slot = e.new_slot(p.ty, p.name);
        e.locals.put(e.a, p, slot).!;
        debug.variable(e, p, slot, (i + 1) as u32);
        params.push(e.a, slot).!;
    }
    e.loops.clear();
    e.cleanups.clear();
    e.scopes.clear();
    e.br(c.start);
    e.at_end(c.start);
    debug.coro_state(e, 0, null);
    coverage.begin(e, f);
    coverage.count_at(e, f.body.!, f.body.!.span);
    stmts.block(e, f.body.!);
    if (!e.terminated()) final(e); // 体走完：最后一次挂起（done 了）
    coverage.end(e);
    api.instruction_erase_from_parent(e.alloca_point.!);
    e.alloca_point = null;
    var offsets: HashMap(*llvm.Value, u64) = .{};
    const frame_size = split(e, rf, pt, &offsets, params.items);
    api.set_initializer(size, api.const_int(e.usize_t(), frame_size, 0));
    debug.end_function(e);
    var slots: List(?u64) = .{};
    for s in params.items { slots.push(e.a, if (s) |v| offsets.get(v) else null).!; }
    ramp(e, f, info, rf, pt, frame_size, slots.items);
    e.coro.!.points.deinit(e.a);
    e.coro = null;
    e.locals.clear();
    e.low_align.clear();
    e.func = null;
    e.cur = null;
    slots.deinit(e.a);
    offsets.deinit(e.a);
    params.deinit(e.a);
}

// 入口：要帧、填头（恢复 / 销毁函数、状态 0）、任务的 promise 记“还没人等”、参数写进它们的栈槽，句柄写进返回值；不跑体
fn ramp(e: *Emitter, f: *hir.Function, info: FnInfo, rf: *llvm.Value, pt: *Type, frame_size: u64, slots: []const ?u64) void {
    const api = e.api;
    e.func = info.func;
    e.at_end(e.new_block("entry"));
    debug.no_location(e); // 入口没有 DISubprogram：指令不能带位置
    e.sret = if (info.sret) api.get_param(info.func, 0) else null;
    const frame = frame_call(e, e.w.frame_alloc.!, &.{api.const_int(e.usize_t(), frame_size, 0)});
    _ = api.build_store(e.b, rf, at(e, frame, resume_at));
    _ = api.build_store(e.b, rf, at(e, frame, destroy_at));
    _ = api.build_store(e.b, e.i32_const(0), at(e, frame, state_at));
    var waiter_off: u64 = 0;
    if (f.promise) |t| waiter_off = promise_offset(e, pt) + api.offset_of_element(e.dl, e.struct_type(t), e.field_slot(t, 1));
    _ = api.build_store(e.b, e.i32_const(#trunc(u32, waiter_off)), at(e, frame, waiter_at_at));
    if (f.promise) |t| _ = api.build_store(e.b, e.null_ptr(), api.build_struct_gep2(e.b, e.struct_type(t), at(e, frame, promise_offset(e, pt)), e.field_slot(t, 1), "")); // 还没人等它
    for p, i in f.params, [0..) {
        const off = slots[i];
        if (off == null) continue;
        const k = info.first[i];
        const v: Val = switch (e.cat(p.ty)) {
            .scalar, .aggregate => .{ .a = api.get_param(info.func, k) }, // 结构体、数组：调用方给的地址，拷进帧
            .pair => .{ .a = api.get_param(info.func, k), .b = api.get_param(info.func, k + 1) },
            .none => continue,
        };
        e.store(at(e, frame, off), p.ty, v);
    }
    const gt = f.ty.!.data.function.ret; // co.Gen(T) / co.Task(T)：第一个字段放句柄（检查时查过）
    if (e.sret) |out| {
        _ = api.build_store(e.b, frame, api.build_struct_gep2(e.b, e.struct_type(gt), out, e.field_slot(gt, 0), ""));
        _ = api.build_ret_void(e.b);
    } else {
        _ = api.build_ret(e.b, frame);
    }
    e.sret = null;
}

// 让出：记下状态号（最后一次另外把恢复函数清成 null：done 了），via 不为空时是对称转移——调 via(awaiter, 自己) 拿到要转去跑的协程；
// may_skip：via 是 awaiter 的 await_suspend(awaiter, 自己) bool，返回 false 就不挂起、直接接着跑。
// 拆以前用一个占位的 switch 连着“接着跑”和“被销毁”两块（跨让出点的值靠它看得出来），拆的时候换掉
pub fn suspend(e: *Emitter, last: bool, via: ?Callee, awaiter: ?*llvm.Value, may_skip: bool) void {
    const api = e.api;
    const c = &e.coro.!;
    const k = c.points.items.len + 1;
    const store = api.build_store(e.b, e.i32_const(k as u32), at(e, c.frame, state_at));
    if (!last) debug.coro_state(e, k as u32, store);
    if (last) _ = api.build_store(e.b, e.null_ptr(), at(e, c.frame, resume_at));
    const resume = if (last) null else e.new_block("coro.resume");
    var next: ?*llvm.Value = null;
    if (via != null) {
        var args = [_]?*llvm.Value{ awaiter, c.frame };
        const r = api.build_call2(e.b, via.ty, via.func, &args, 2, "");
        if (may_skip) {
            const real = e.new_block("coro.suspend");
            _ = e.cond_br(r, real, resume.!);
            e.at_end(real);
        } else {
            next = r;
        }
    }
    const destroy = if (last) c.cleanup else e.new_block("coro.destroy");
    const sw = api.build_switch(e.b, api.const_int(e.int_t(8), 0, 0), c.placeholder, 2);
    api.add_case(sw, api.const_int(e.int_t(8), 0, 0), resume orelse c.cleanup);
    api.add_case(sw, api.const_int(e.int_t(8), 1, 0), destroy);
    c.points.push(e.a, .{ .term = sw, .resume_bb = resume, .destroy_bb = destroy, .next }).!;
    if (last) return;
    e.at_end(destroy); // 被销毁：先跑这里登记着的 清理操作，再还帧
    stmts.run_cleanups(e, 0, .no);
    if (!e.terminated()) e.br(c.cleanup);
    e.at_end(resume.!);
}

// 调的函数：函数值和它的类型
pub const Callee = struct { func: *llvm.Value, ty: *llvm.Type };

// 最后一次挂起：任务转去跑等它的协程（没人等就回到恢复它的人），生成器直接挂起。各处的 return 和走到末尾都跳到同一个块（第一次用到时造）
pub fn final(e: *Emitter) void {
    if (e.coro.!.final_bb == null) {
        const here = e.api.get_insert_block(e.b);
        const bb = e.new_block("coro.final");
        e.coro.!.final_bb = bb;
        e.at_end(bb);
        const c = e.coro.!;
        if (c.task) |t| suspend(e, true, wrapper(e, t, true), c.promise, false) else suspend(e, true, null, null, false);
        if (here != null) e.at_end(here);
    }
    e.br(e.coro.!.final_bb.!);
}

// 对称转移用的两个小函数（每种 promise 一对，内联掉）：
//   await(子任务, 自己)：把自己记进子任务的 promise（做完转回来），返回子任务（马上转去跑它）
//   final(_, 自己)：返回等自己的协程，没有就返回什么也不做的 noop 协程
fn wrapper(e: *Emitter, pt: *Type, is_final: bool) Callee {
    const api = e.api;
    var ps = [_]?*llvm.Type{ e.ptr_t(), e.ptr_t() };
    const fty = api.function_type(e.ptr_t(), &ps, 2, 0);
    const cache = if (is_final) &e.final_wrappers else &e.await_wrappers;
    if (cache.get(pt)) |f| return .{ .func = f, .ty = fty };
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
    const off = promise_offset(e, pt);
    if (!is_final) {
        const child = api.get_param(f, 0);
        _ = api.build_store(e.b, api.get_param(f, 1), api.build_struct_gep2(e.b, lt, at(e, child, off), e.field_slot(pt, 1), ""));
        _ = api.build_ret(e.b, child);
    } else {
        const waiter = api.build_load2(e.b, e.ptr_t(), api.build_struct_gep2(e.b, lt, at(e, api.get_param(f, 1), off), e.field_slot(pt, 1), ""), "");
        if (trampoline(e)) { // 蹦床：没人等就返回 null（循环停下）
            _ = api.build_ret(e.b, waiter);
        } else {
            _ = api.build_ret(e.b, api.build_select(e.b, api.build_is_not_null(e.b, waiter, ""), waiter, noop_frame(e), ""));
        }
    }
    if (here != null) e.at_end(here);
    if (loc != null) api.set_current_debug_location2(e.b, loc);
    return .{ .func = f, .ty = fty };
}

// 什么也不做的协程（没人等的任务做完时转去跑它）：头里两个函数都是直接返回的那个；每个模块一份
fn noop_frame(e: *Emitter) *llvm.Value {
    const api = e.api;
    if (api.get_named_global(e.m, "bs.coro.noop")) |g| return g;
    const fnv = api.add_function(e.m, "bs.coro.noop.fn", resume_type(e));
    api.set_linkage(fnv, .internal);
    e.common_attrs(fnv);
    const here = api.get_insert_block(e.b);
    e.at_end(api.append_basic_block_in_context(e.ctx, fnv, "entry"));
    ret_none(e);
    if (here != null) e.at_end(here);
    const pad = api.array_type2(e.int_t(8), 8 - api.pointer_size(e.dl)); // 64 位上是 [0 x i8]
    var fields = [_]?*llvm.Type{ e.ptr_t(), pad, e.ptr_t(), pad, e.int_t(64) };
    const ty = api.struct_type_in_context(e.ctx, &fields, 5, 0);
    const g = api.add_global(e.m, ty, "bs.coro.noop");
    var vals = [_]?*llvm.Value{ fnv, api.const_null(pad), fnv, api.const_null(pad), api.const_int(e.int_t(64), 0, 0) };
    api.set_initializer(g, api.const_struct_in_context(e.ctx, &vals, 5, 0));
    api.set_linkage(g, .internal);
    return g;
}

// await t：对称转移去跑 t，t 做完时转回来；取结果、放掉 t 的帧（拆的时候 t 的句柄降成栈槽、跟着进帧）
pub fn await_task(e: *Emitter, x: *hir.Expr, aw: *hir.Await) Val {
    const api = e.api;
    if (aw.suspend) |s| { // await 一个 awaiter 的挂起点：await_suspend(awaiter, 自己) bool
        const self = exprs.value(e, aw.task).a;
        debug.at(e, x.span);
        const info = e.declare(s);
        suspend(e, false, .{ .func = info.func, .ty = info.ty }, self, true);
        return .{};
    }
    const t = exprs.emit(e, aw.task);
    const tt = aw.task.ty;
    const child = api.build_load2(e.b, e.ptr_t(), api.build_struct_gep2(e.b, e.struct_type(tt), t.a, e.field_slot(tt, 0), ""), "");
    debug.at(e, x.span);
    const pt = aw.promise.!;
    suspend(e, false, wrapper(e, pt, false), child, false);
    if (aw.resume_only) return .{}; // for await：流 yield 了或者做完了，接下来的由展开的代码看
    const res = api.build_struct_gep2(e.b, e.struct_type(pt), at(e, child, promise_offset(e, pt)), e.field_slot(pt, 0), "");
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
    destroy_handle(e, child);
    return r;
}

// #coro_resume / #coro_destroy / #coro_done / #coro_promise（intrinsics.bsl 调）：按帧的头
pub fn resume_handle(e: *Emitter, h: *llvm.Value) void {
    call_slot(e, h, resume_at, 0);
}

pub fn destroy_handle(e: *Emitter, h: *llvm.Value) void {
    call_slot(e, h, destroy_at, 1);
}

pub fn done_handle(e: *Emitter, h: *llvm.Value) *llvm.Value {
    return e.api.build_is_null(e.b, e.api.build_load2(e.b, e.ptr_t(), h, ""), "");
}

pub fn promise_of(e: *Emitter, h: *llvm.Value, t: *Type) *llvm.Value {
    return at(e, h, promise_offset(e, t));
}

fn call_slot(e: *Emitter, h: *llvm.Value, off: u64, mode: u32) void {
    const api = e.api;
    const f = api.build_load2(e.b, e.ptr_t(), at(e, h, off), "");
    var args = [_]?*llvm.Value{ h, e.i32_const(mode) };
    const r = api.build_call2(e.b, resume_type(e), f, &args, 2, "");
    if (!trampoline(e) or mode != 0) return; // 销毁不转移
    // 蹦床：恢复函数返回了接下来要跑的帧就接着跑它，直到返回 null
    const from = api.get_insert_block(e.b).!;
    const check = e.new_block("coro.next");
    const again = e.new_block("coro.run");
    const done = e.new_block("coro.ran");
    e.br(check);
    e.at_end(check);
    const n = api.build_phi(e.b, e.ptr_t(), "");
    _ = e.cond_br(api.build_is_not_null(e.b, n, ""), again, done);
    e.at_end(again);
    const g = api.build_load2(e.b, e.ptr_t(), at(e, n, resume_at), "");
    var args2 = [_]?*llvm.Value{ n, e.i32_const(0) };
    const r2 = api.build_call2(e.b, resume_type(e), g, &args2, 2, "");
    e.br(check);
    var vals = [_]?*llvm.Value{ r, r2 };
    var blocks = [_]?*llvm.BasicBlock{ from, again };
    api.add_incoming(n, &vals, &blocks, 2);
    e.at_end(done);
}

// 协程里的 return：值写进 promise 的第 0 个字段（任务、流）；生成器没有返回值
pub fn result_slot(e: *Emitter) ?*llvm.Value {
    const c = e.coro;
    if (c == null) return e.sret;
    const t = c.task;
    if (t == null) return null;
    return e.api.build_struct_gep2(e.b, e.struct_type(t), c.promise, e.field_slot(t, 0), "");
}

// yield：值写进 promise（流写进第 0 个字段、对称转移回等它的；生成器写进 promise、回到恢复它的）
pub fn yield_value(e: *Emitter, s: *hir.Stmt, y: *hir.Expr) void {
    const c = e.coro.!;
    const out = if (c.task) |t| e.api.build_struct_gep2(e.b, e.struct_type(t), c.promise, e.field_slot(t, 0), "") else c.promise;
    if (e.cat(y.ty) == .aggregate) exprs.emit_into(e, y, out) else e.store(out, y.ty, exprs.emit(e, y));
    debug.at(e, s.span);
    if (c.task) |t| suspend(e, false, wrapper(e, t, true), c.promise, false) else suspend(e, false, null, null, false);
}

// ---------------------------------------------------------------- 拆

// 拆恢复函数：跨块的值和 phi 降成栈槽、栈槽挪进帧（offsets 记下每个栈槽的偏移）、占位的 switch 换成返回 / 转移、入口加分派。返回帧的大小
fn split(e: *Emitter, rf: *llvm.Value, pt: *Type, offsets: *HashMap(*llvm.Value, u64), params: []const ?*llvm.Value) u64 {
    const api = e.api;
    const c = &e.coro.!;
    const entry = api.get_entry_basic_block(rf).!;
    demote_phis(e, rf, entry);
    demote_values(e, rf, entry);
    // 栈槽都在入口块里（codegen 的 alloca 和上面降出来的）：要跨让出点的和参数挪进帧，别的留作恢复函数自己的栈槽（Crossing）
    var cur: u64 = promise_offset(e, pt) + e.size_of(pt);
    var allocas: List(*llvm.Value) = .{};
    var it = api.get_first_instruction(entry);
    while (it) |i| : (it = api.get_next_instruction(i)) {
        if (api.get_instruction_opcode(i) == .alloca) allocas.push(e.a, i).!;
    }
    var cross = Crossing.init(e, rf, c.points.items);
    for slot in allocas.items {
        if (!params.contains(slot) and !cross.needs_frame(e, slot)) continue;
        const ty = api.get_allocated_type(slot);
        const al = #min(#max(api.get_alignment(slot), api.abi_alignment_of_type(e.dl, ty)), frame_align) as u64;
        const off = num.next_multiple_of(cur, al);
        cur = off + api.abi_size_of_type(e.dl, ty);
        api.position_builder_before(e.b, slot);
        const g = at(e, c.frame, off);
        api.replace_all_uses_with(slot, g);
        api.instruction_erase_from_parent(slot);
        offsets.put(e.a, slot, off).!;
    }
    // 占位的 switch：记过状态号了，返回（对称转移的先 musttail 调下一个的恢复函数；蹦床的目标上把它返回给 #coro_resume 的循环）
    for p in c.points.items {
        api.position_builder_before(e.b, p.term);
        if (p.next) |n| {
            if (trampoline(e)) {
                _ = api.build_ret(e.b, n);
            } else {
                const f = api.build_load2(e.b, e.ptr_t(), at(e, n, resume_at), "");
                var args = [_]?*llvm.Value{ n, e.i32_const(0) };
                const call = api.build_call2(e.b, resume_type(e), f, &args, 2, "");
                api.set_tail_call_kind(call, .must_tail);
                _ = api.build_ret_void(e.b);
            }
        } else {
            ret_none(e);
        }
        api.instruction_erase_from_parent(p.term);
    }
    api.delete_basic_block(c.placeholder);
    // 入口的分派：状态号 × 2 + 模式（0 恢复、1 销毁）；状态 0 是还没开始
    const br = api.get_basic_block_terminator(entry).!;
    api.position_builder_before(e.b, br);
    set_current(e, c.frame);
    const st = api.build_load2(e.b, e.int_t(32), at(e, c.frame, state_at), "state");
    const idx = api.build_or(e.b, api.build_shl(e.b, st, e.i32_const(1), ""), api.get_param(rf, 1), "");
    const bad = e.new_block("coro.bad");
    const sw = api.build_switch(e.b, idx, bad, (2 + 2 * c.points.items.len) as u32);
    api.add_case(sw, e.i32_const(0), c.start);
    api.add_case(sw, e.i32_const(1), c.cleanup);
    for p, i in c.points.items, [0..) {
        const k = (i + 1) as u32;
        if (p.resume_bb) |r| api.add_case(sw, e.i32_const(2 * k), r);
        api.add_case(sw, e.i32_const(2 * k + 1), p.destroy_bb);
    }
    api.instruction_erase_from_parent(br);
    api.position_builder_before(e.b, sw);
    debug.bind_coro(e, c.frame, offsets, sw, state_at);
    e.at_end(bad);
    _ = api.build_unreachable(e.b);
    const exit_value: u64 = num.next_multiple_of(cur, frame_align);
    cross.deinit();
    allocas.deinit(e.a);
    return exit_value;
}

// 哪些栈槽要进帧（活跃分析，plan.md“协程的帧”一行的③；同 LLVM CoroFrame 的 SuspendCrossingInfo，按块算）：
// 让出点是“占位 switch 所在的块 → 恢复块 / 销毁块”的边。一个栈槽在某个让出点之前走得到它的块（pre）和之后走得到的块（post）里都有访问，
// 它的值就可能要跨过让出点、放进帧（循环里的让出点：同一个块两边都在）。地址逃出去的（传给函数、存进内存、转成整数）保守地进帧。
// 只在两次让出之间用的留在恢复函数的栈上：帧小了，O2 的 mem2reg / SROA 也能把它们提进寄存器（放在帧里的每次都读写内存）
const Crossing = struct {
    arena: mem.Arena,
    index: HashMap(*llvm.BasicBlock, u32) = .{}, // 块 → 编号（按出现的先后）
    pre: List([]bool) = .{}, // 第 k 个让出点：走得到它所在块的块（含它自己）
    post: List([]bool) = .{}, // 第 k 个让出点：从它的恢复块、销毁块走得到的块

    fn init(e: *Emitter, rf: *llvm.Value, points: []const Point) Crossing {
        const api = e.api;
        var x = Crossing{ .arena = mem.Arena.init(e.a) };
        const al = x.arena.allocator();
        var blocks: List(*llvm.BasicBlock) = .{};
        var bb = api.get_first_basic_block(rf);
        while (bb) |b| : (bb = api.get_next_basic_block(b)) {
            x.index.put(al, b, blocks.items.len as u32).!;
            blocks.push(al, b).!;
        }
        const n = blocks.items.len;
        const succ = mem.alloc(al, List(u32), n).!;
        const pred = mem.alloc(al, List(u32), n).!;
        for i in [0..n) {
            succ[i] = .{};
            pred[i] = .{};
        }
        for b, i in blocks.items, [0..) {
            const t = api.get_basic_block_terminator(b);
            if (t == null) continue;
            for k in [0 .. api.get_num_successors(t) as usize) {
                const j = x.index.get(api.get_successor(t, k as u32)).!;
                succ[i].push(al, j).!;
                pred[j].push(al, i as u32).!;
            }
        }
        for p in points {
            const s = x.index.get(api.get_instruction_parent(p.term).!).!;
            x.pre.push(al, closure(al, pred, &.{s})).!;
            const d = x.index.get(p.destroy_bb).!;
            const after = if (p.resume_bb) |r| closure(al, succ, &.{ x.index.get(r).!, d }) else closure(al, succ, &.{d});
            x.post.push(al, after).!;
        }
        const exit_value = x;
        blocks.deinit(al);
        return exit_value;
    }

    fn deinit(self: *Crossing) void {
        self.arena.deinit();
    }

    fn needs_frame(self: *Crossing, e: *Emitter, slot: *llvm.Value) bool {
        var used: List(u32) = .{};
        if (!self.accesses(e, slot, &used)) { used.deinit(self.arena.allocator()); return true; }; // 地址逃出去了
        for pre, k in self.pre.items, [0..) {
            const post = self.post.items[k];
            var before = false;
            var after = false;
            for u in used.items {
                before = before or pre[u];
                after = after or post[u];
            }
            if (before and after) { used.deinit(self.arena.allocator()); return true; };
        }
        used.deinit(self.arena.allocator());
        return false;
    }

    // p（栈槽，或者从它算出来的地址）在哪些块里被读写（记进 used）；地址逃出去了是 false。内建（memcpy、memset、lifetime……）算读写
    fn accesses(self: *Crossing, e: *Emitter, p: *llvm.Value, used: *List(u32)) bool {
        const api = e.api;
        var u = api.get_first_use(p);
        while (u) |use| : (u = api.get_next_use(use)) {
            const user = api.get_user(use);
            switch (api.get_instruction_opcode(user)) {
                .load => {},
                .store => {
                    if (api.get_operand(user, 0) == p) return false; // 存的是地址本身
                },
                .get_element_ptr, .bit_cast, .addr_space_cast => {
                    if (!self.accesses(e, user, used)) return false;
                },
                .call => {
                    if (api.get_intrinsic_id(api.get_called_value(user)) == 0) return false;
                },
                else => return false,
            }
            used.push(self.arena.allocator(), self.index.get(api.get_instruction_parent(user).!).!).!;
        }
        return true;
    }
};

// from 这几个块顺着 adj 走得到的块（含它们自己）
fn closure(al: mem.Allocator, adj: []List(u32), from: []const u32) []bool {
    const seen = mem.alloc(al, bool, adj.len).!;
    for *s in seen { s.* = false; }
    var work: List(u32) = .{};
    for f in from {
        if (seen[f]) continue;
        seen[f] = true;
        work.push(al, f).!;
    }
    while (work.pop()) |i| {
        for j in adj[i].items {
            if (seen[j]) continue;
            seen[j] = true;
            work.push(al, j).!;
        }
    }
    const exit_value = seen;
    work.deinit(al);
    return exit_value;
}

// phi 降成栈槽：每个来路的块末尾存进去，原处读出来（同 LLVM 的 DemotePHIToStack）
fn demote_phis(e: *Emitter, rf: *llvm.Value, entry: *llvm.BasicBlock) void {
    const api = e.api;
    var phis: List(*llvm.Value) = .{};
    var bb = api.get_first_basic_block(rf);
    while (bb) |b| : (bb = api.get_next_basic_block(b)) {
        var it = api.get_first_instruction(b);
        while (it) |i| : (it = api.get_next_instruction(i)) {
            if (api.get_instruction_opcode(i) == .phi) phis.push(e.a, i).!;
        }
    }
    for p in phis.items {
        const ty = api.type_of(p);
        const slot = entry_slot(e, entry, ty);
        for k in [0 .. api.count_incoming(p) as usize) {
            api.position_builder_before(e.b, api.get_basic_block_terminator(api.get_incoming_block(p, k as u32)).!);
            _ = api.build_store(e.b, api.get_incoming_value(p, k as u32), slot);
        }
        var first = api.get_first_instruction(api.get_instruction_parent(p).!).!;
        while (api.get_instruction_opcode(first) == .phi) first = api.get_next_instruction(first).!;
        api.position_builder_before(e.b, first);
        const l = api.build_load2(e.b, ty, slot, "");
        api.replace_all_uses_with(p, l);
        api.instruction_erase_from_parent(p);
    }
    phis.deinit(e.a);
}

// 在别的块里用到的值降成栈槽：定义处后面存进去、每个用的地方前面读出来（同 LLVM 的 DemoteRegToStack）。
// 入口块里的不用降：每次进恢复函数都先跑一遍入口（只有帧上的地址这些）
fn demote_values(e: *Emitter, rf: *llvm.Value, entry: *llvm.BasicBlock) void {
    const api = e.api;
    var vals: List(*llvm.Value) = .{};
    var bb = api.get_first_basic_block(rf);
    while (bb) |b| : (bb = api.get_next_basic_block(b)) {
        if (b == entry) continue;
        var it = api.get_first_instruction(b);
        while (it) |i| : (it = api.get_next_instruction(i)) {
            if (api.get_type_kind(api.type_of(i)) == .void) continue;
            if (used_elsewhere(e, i, b)) vals.push(e.a, i).!;
        }
    }
    var users: List(*llvm.Value) = .{};
    for v in vals.items {
        const home = api.get_instruction_parent(v).!;
        const ty = api.type_of(v);
        users.clear();
        var u = api.get_first_use(v);
        while (u) |use| : (u = api.get_next_use(use)) {
            const user = api.get_user(use);
            if (api.get_instruction_parent(user) != home and !users.items.contains(user)) users.push(e.a, user).!;
        }
        const slot = entry_slot(e, entry, ty);
        api.position_builder_before(e.b, api.get_next_instruction(v).!);
        _ = api.build_store(e.b, v, slot);
        for user in users.items {
            api.position_builder_before(e.b, user);
            const l = api.build_load2(e.b, ty, slot, "");
            for k in [0 .. api.get_num_operands(user) as usize) {
                if (api.get_operand(user, k as u32) == v) api.set_operand(user, k as u32, l);
            }
        }
    }
    users.deinit(e.a);
    vals.deinit(e.a);
}

fn used_elsewhere(e: *Emitter, v: *llvm.Value, home: *llvm.BasicBlock) bool {
    var u = e.api.get_first_use(v);
    while (u) |use| : (u = e.api.get_next_use(use)) {
        if (e.api.get_instruction_parent(e.api.get_user(use)) != home) return true;
    }
    return false;
}

// 入口块开头的栈槽（之后跟着别的栈槽一起挪进帧）
fn entry_slot(e: *Emitter, entry: *llvm.BasicBlock, ty: *llvm.Type) *llvm.Value {
    e.api.position_builder_before(e.b, e.api.get_first_instruction(entry).!);
    return e.api.build_alloca(e.b, ty, "");
}
