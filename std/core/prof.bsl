//*
性能分析（std.md 的 std.core.prof）：区段、帧、数值曲线、消息、线程名、内存，接 Tracy（v0.15 的客户端放在
runtime/third_party/tracy，basalt build / run / test --profile 才编进去、开 TRACY_ENABLE，用 Tracy 的界面连上看）。
不开 --profile 时这些都是空的：只走 builtin.profile 为真的那支，编译期就去掉，也不链 Tracy。

    var z = prof.zone(#src(), "update");   // 区段：块结束时关（scope 变量的 deinit）
    // 用完后调用 z.deinit()，提前返回也要释放。
    prof.frame();                            // 一帧结束
    prof.plot("fps", fps);                   // 数值曲线

std 自己报过去的：线程名（thread.spawn 的 .name）、mem.Gpa 的分配和释放、std.core.sync 的锁（谁在等、拿着多久，名字是锁的类型）、
有栈协程的切换（Tracy 的纤程：协程里的区段跨过让出也不和 resume 它的那边混在一起）。
*//
import builtin;

const ZoneCtx = struct { id: u32, active: i32 };

// 一个区段：zone 开、deinit 关（结束时调用 z.deinit()）
pub const Zone = struct {
    ctx: ZoneCtx,

    pub fn deinit(self: *Zone) void {
        if (builtin.profile) ___tracy_emit_zone_end(self.ctx);
    }
};

// 开一个区段：src 写 #src()（文件、行、函数名记进 Tracy），name 是界面上显示的名字（空的显示函数名）
pub fn zone(src: builtin.Src, name: []const u8) Zone {
    if (builtin.profile) {
        const loc = ___tracy_alloc_srcloc_name(
            src.line, src.file.ptr, src.file.len, src.func.ptr, src.func.len, name.ptr, name.len, 0
        );
        return .{ .ctx = ___tracy_emit_zone_begin_alloc(loc, 1) };
    }
    return .{ .ctx = .{ .id = 0, .active = 0 } };
}

// 一帧结束（Tracy 按帧切时间线）
pub fn frame() void {
    if (builtin.profile) ___tracy_emit_frame_mark(null);
}

// 数值曲线的一个点：name 要一直活着（写字符串字面量）
pub fn plot(name: [*:0]const u8, value: f64) void {
    if (builtin.profile) ___tracy_emit_plot(name, value);
}

// 时间线上的一条消息
pub fn message(text: []const u8) void {
    if (builtin.profile) ___tracy_emit_logString(2, 0, 0, text.len, text.ptr); // 2：TracyMessageSeverityInfo
}

// 给当前线程在 Tracy 里起名（thread.spawn 的 .name 自己报；主线程要自己调）；最多 63 字节
pub fn thread_name(name: []const u8) void {
    if (builtin.profile) {
        var buf: [64]u8 = undefined;
        const n = #min(name.len, 63);
        for i in [0..n) { buf[i] = name[i]; }
        buf[n] = 0;
        ___tracy_set_thread_name(&buf); // Tracy 拷一份
    }
}

// 分配器报过去的：p 起 size 字节分配了 / 放掉了（mem.Gpa 自己报；自己写的分配器也可以调）
pub fn alloc(p: [*]u8, size: usize) void {
    if (builtin.profile) ___tracy_emit_memory_alloc(p, size, 0);
}

pub fn free(p: [*]u8) void {
    if (builtin.profile) ___tracy_emit_memory_free(p, 0);
}

// ---------------------------------------------------------------- 纤程（有栈协程）

// 这个线程开始跑名字是 name 的纤程（std.core.co 切进协程时调；名字要一直有效、各不相同：Tracy 按地址认）
pub fn fiber_enter(name: [*:0]const u8) void {
    if (builtin.profile) ___tracy_fiber_enter(name);
}

// 这个线程回到自己（不在任何纤程里）
pub fn fiber_leave() void {
    if (builtin.profile) ___tracy_fiber_leave();
}

// 一个新的纤程名字："co 1"、"co 2"……：放在 4096 个轮着用的静态缓冲里（一直有效；过了 4096 个才重名）
pub fn fiber_name() [*:0]const u8 {
    const n = #atomic_rmw(&fiber_count, .add, 1, .relaxed) + 1;
    const slot = &fiber_names[(n & (fiber_slots - 1)) as usize];
    var at: usize = 0;
    for c in "co " {
        slot[at] = c;
        at += 1;
    }
    var digits: [20]u8 = undefined;
    var k: usize = 0;
    var v = n;
    while (true) {
        digits[k] = '0' + (v % 10) as u8;
        k += 1;
        v /= 10;
        if (v == 0) break;
    }
    while (k > 0) {
        k -= 1;
        slot[at] = digits[k];
        at += 1;
    }
    slot[at] = 0;
    return slot[0..].ptr as [*:0]const u8;
}

const fiber_slots: usize = 4096;
@align(8) var fiber_count: u64 = 0;
var fiber_names: [fiber_slots][24]u8 = #zero([fiber_slots][24]u8);

extern fn ___tracy_fiber_enter(name: [*:0]const u8) void;
extern fn ___tracy_fiber_leave() void;

// ---------------------------------------------------------------- 锁

// std.core.sync 的锁加锁、放锁时报过去（它的四个钩子调；别的锁要报也调这几个）。锁按地址认：第一次用到时在 Tracy 里登记
// （名字是 name：锁的类型），读写锁登记成共享的（shared）、读锁走共享的那几个（read）。地址的表是固定大小、不加锁的
// （开放寻址，比较交换占位）：满了的不报；锁放掉以后同一个地址上的新锁算同一把（同 TSan 按地址认）。
// 没开 TRACY_ON_DEMAND：before_lock 总要后面的 after_lock，不用带着它的返回值

// 开始等锁
pub fn lock_wait(addr: *anyopaque, name: []const u8, shared: bool, read: bool) void {
    if (builtin.profile) {
        const c = lockable(addr, name, shared) ?? return;
        if (read) _ = ___tracy_before_lock_shared_shared_lockable_ctx(c)
        else if (shared) _ = ___tracy_before_lock_shared_lockable_ctx(c)
        else _ = ___tracy_before_lock_lockable_ctx(c);
    }
}

// 拿到锁了
pub fn lock_got(addr: *anyopaque, name: []const u8, shared: bool, read: bool) void {
    if (builtin.profile) {
        const c = lockable(addr, name, shared) ?? return;
        if (read) ___tracy_after_lock_shared_shared_lockable_ctx(c)
        else if (shared) ___tracy_after_lock_shared_lockable_ctx(c)
        else ___tracy_after_lock_lockable_ctx(c);
    }
}

// 试着拿锁（不等）的结果
pub fn lock_tried(addr: *anyopaque, name: []const u8, shared: bool, read: bool, acquired: bool) void {
    if (builtin.profile) {
        const c = lockable(addr, name, shared) ?? return;
        const got: i32 = if (acquired) 1 else 0;
        if (read) ___tracy_after_try_lock_shared_shared_lockable_ctx(c, got)
        else if (shared) ___tracy_after_try_lock_shared_lockable_ctx(c, got)
        else ___tracy_after_try_lock_lockable_ctx(c, got);
    }
}

// 要放锁了
pub fn lock_release(addr: *anyopaque, name: []const u8, shared: bool, read: bool) void {
    if (builtin.profile) {
        const c = lockable(addr, name, shared) ?? return;
        if (read) ___tracy_before_unlock_shared_shared_lockable_ctx(c)
        else if (shared) ___tracy_before_unlock_shared_lockable_ctx(c)
        else ___tracy_before_unlock_lockable_ctx(c);
    }
}

const lock_slots: usize = 4096;
var lock_keys: [lock_slots]usize = #zero([lock_slots]usize); // 锁的地址（0 是空的）
var lock_ctxs: [lock_slots]usize = #zero([lock_slots]usize); // 登记好的上下文（0 是还在登记）

const SrcLoc = struct {
    name: ?[*:0]const u8,
    function: [*:0]const u8,
    file: [*:0]const u8,
    line: u32,
    color: u32,
};

var lock_src = SrcLoc{
    .name = null,
    .function = "lock",
    .file = "std/core/concurrent/sync.bsl",
    .line = 0,
    .color = 0
};

// 地址对应的 Tracy 锁（没有就登记）；表满了是 null
fn lockable(addr: *anyopaque, name: []const u8, shared: bool) ?*anyopaque {
    if (!builtin.profile) return null;
    const key = #int_from_ptr(addr);
    var i = (((key as u64) >> 4) *% 0x9E3779B97F4A7C15 >> 52) as usize; // 高 12 位（4096 个槽；按 64 位算，32 位的目标上也一样）
    var probes: usize = 0;
    while (probes < lock_slots) : (probes += 1) {
        const k = #atomic_load(&lock_keys[i], .acquire);
        if (k == key) {
            while (true) { // 别的线程刚占了这个槽、还在登记
                const c = #atomic_load(&lock_ctxs[i], .acquire);
                if (c != 0) return #ptr_from_int(*anyopaque, c);
                #spin_hint();
            }
        }
        if (k == 0) {
            if (#atomic_cmpxchg(&lock_keys[i], 0, key, .acq_rel, .acquire) != null) continue; // 别人先占了：再看这个槽
            const c = if (shared) ___tracy_announce_shared_lockable_ctx(&lock_src)
                else ___tracy_announce_lockable_ctx(&lock_src);
            if (shared) ___tracy_custom_name_shared_lockable_ctx(c, name.ptr, name.len)
            else ___tracy_custom_name_lockable_ctx(c, name.ptr, name.len);
            #atomic_store(&lock_ctxs[i], #int_from_ptr(c), .release);
            return c;
        }
        i = (i + 1) & (lock_slots - 1);
    }
    return null;
}

extern fn ___tracy_announce_lockable_ctx(src: *const SrcLoc) *anyopaque;
extern fn ___tracy_custom_name_lockable_ctx(c: *anyopaque, name: [*]const u8, len: usize) void;
extern fn ___tracy_before_lock_lockable_ctx(c: *anyopaque) i32;
extern fn ___tracy_after_lock_lockable_ctx(c: *anyopaque) void;
extern fn ___tracy_after_try_lock_lockable_ctx(c: *anyopaque, acquired: i32) void;
extern fn ___tracy_before_unlock_lockable_ctx(c: *anyopaque) void;
extern fn ___tracy_announce_shared_lockable_ctx(src: *const SrcLoc) *anyopaque;
extern fn ___tracy_custom_name_shared_lockable_ctx(c: *anyopaque, name: [*]const u8, len: usize) void;
extern fn ___tracy_before_lock_shared_lockable_ctx(c: *anyopaque) i32;
extern fn ___tracy_after_lock_shared_lockable_ctx(c: *anyopaque) void;
extern fn ___tracy_after_try_lock_shared_lockable_ctx(c: *anyopaque, acquired: i32) void;
extern fn ___tracy_before_unlock_shared_lockable_ctx(c: *anyopaque) void;
extern fn ___tracy_before_lock_shared_shared_lockable_ctx(c: *anyopaque) i32;
extern fn ___tracy_after_lock_shared_shared_lockable_ctx(c: *anyopaque) void;
extern fn ___tracy_after_try_lock_shared_shared_lockable_ctx(c: *anyopaque, acquired: i32) void;
extern fn ___tracy_before_unlock_shared_shared_lockable_ctx(c: *anyopaque) void;

extern fn ___tracy_alloc_srcloc_name(
    line: u32, source: [*]const u8, source_len: usize, function: [*]const u8, function_len: usize, name: [*]const u8,
    name_len: usize, color: u32
) u64;
extern fn ___tracy_emit_zone_begin_alloc(srcloc: u64, active: i32) ZoneCtx;
extern fn ___tracy_emit_zone_end(ctx: ZoneCtx) void;
extern fn ___tracy_emit_frame_mark(name: ?[*:0]const u8) void;
extern fn ___tracy_emit_plot(name: [*:0]const u8, value: f64) void;
extern fn ___tracy_emit_logString(severity: i8, color: i32, callstack_depth: i32, len: usize, text: [*]const u8) void;
extern fn ___tracy_set_thread_name(name: [*]const u8) void;
extern fn ___tracy_emit_memory_alloc(p: [*]u8, size: usize, secure: i32) void;
extern fn ___tracy_emit_memory_free(p: [*]u8, secure: i32) void;
