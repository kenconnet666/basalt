//! 线程（pthread 的那几个，照 musl 的 pthread_create.c / clone.s）、时间、sysconf。
//! 一个线程一段映射：[保护页][栈][TLS 块][Thread]；clone 带 SETTLS（线程指针按架构摆好，tp + arch.thread_slot 是 Thread）、
//! CHILD_CLEARTID（线程结束时内核把 tid 清零、唤醒等它的）。分离的线程结束时自己放掉映射（先 set_tid_address(0)，再在汇编里
//! munmap、exit：放掉以后不能再碰栈）。clone、放掉自己的汇编在 arch.<架构>.bsl。

import .sys.{Sys, call, raw, raw6, int, s, p, map, unmap, set_errno, tls_bytes, tls_place, thread_pointer, align_up};
import .arch.{clone, unmap_and_exit};
import .mem.{flush_thread_cache};
import .arch;
import .abi;

pub const Thread = struct {
    tid: u32 = 0, // CLONE_CHILD_CLEARTID：线程结束时内核清零、按共享的 futex 唤醒
    state: u32 = 0, // 0 跑着、能 join；1 分离了；2 跑完了（还没人收）
    start: usize = 0,
    arg: usize = 0,
    ret: usize = 0,
    map_at: usize = 0, // 整段映射（主线程是 0：不放）
    map_len: usize = 0,
};

var main_thread: Thread = .{};

// 这个线程的 Thread 存在线程指针旁边的一格（arch.thread_slot）
fn slot(tp: usize) *usize {
    return #ptr_from_int(*usize, #bit_cast(usize, #bit_cast(isize, tp) + arch.thread_slot));
}

pub fn init_main() void {
    main_thread.tid = #trunc(u32, raw(.gettid, 0, 0, 0) as usize);
    slot(thread_pointer()).* = #int_from_ptr(&main_thread);
}

pub fn current() *Thread {
    return #ptr_from_int(*Thread, slot(thread_pointer()).*);
}

// pthread_attr_t：只用第一个字（栈的大小，0 是默认）
const default_stack: usize = 8 << 20;
const guard: usize = 4096;

export fn pthread_attr_init(attr: *[7]usize) i32 {
    for i in [0..7) { attr[i] = 0; }
    return 0;
}

export fn pthread_attr_destroy(attr: *[7]usize) i32 {
    _ = attr;
    return 0;
}

export fn pthread_attr_setstacksize(attr: *[7]usize, size: usize) i32 {
    if (size < 16384) return 22; // EINVAL
    attr[0] = size;
    return 0;
}

// CLONE_VM | FS | FILES | SIGHAND | THREAD | SYSVSEM | SETTLS | PARENT_SETTID | CHILD_CLEARTID
const thread_flags: usize = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x40000 | 0x80000 | 0x100000 | 0x200000;

export fn pthread_create(
    out: *usize, attr: ?*const [7]usize, start: *fn (?*anyopaque) ?*anyopaque, arg: ?*anyopaque
) i32 {
    const want = if (attr) |a| (if (a[0] != 0) a[0] else default_stack) else default_stack;
    const stack = align_up(want, 4096);
    const meta = align_up(tls_bytes() + #size_of(Thread) + 16, 4096);
    const len = guard + stack + meta;
    const at = map(len) ?? return 11; // EAGAIN
    _ = raw(.mprotect, at, guard, 0); // 保护页：栈用完了是段错误，不是悄悄写到别处
    const top = at + guard + stack;
    const tp = tls_place(top);
    const th = #ptr_from_int(*Thread, align_up(top + tls_bytes(), 16));
    th.* = .{ .start = #int_from_ptr(start), .arg = p(arg), .map_at = at, .map_len = len };
    slot(tp).* = #int_from_ptr(th);
    const r = clone(
        thread_flags, top, #int_from_ptr(&th.tid), #int_from_ptr(&th.tid), tp, #int_from_ptr(th), thread_entry()
    );
    if (r < 0) {
        unmap(at, len);
        return #trunc(i32, -r);
    }
    out.* = #int_from_ptr(th);
    return 0;
}

fn thread_entry() usize {
    const f: *fn (*Thread) void = thread_main;
    return #int_from_ptr(f);
}

fn thread_main(th: *Thread) void {
    const start = #ptr_from_int(*fn (?*anyopaque) ?*anyopaque, th.start);
    const arg: ?*anyopaque = if (th.arg == 0) null else #ptr_from_int(*anyopaque, th.arg);
    const ret = start(arg);
    th.ret = if (ret) |r| #int_from_ptr(r) else 0;
    flush_thread_cache(); // malloc 按线程攒的块还回去
    if (#atomic_cmpxchg(&th.state, 0, 2, .acq_rel, .acquire) != null) { // 分离了：自己放掉
        _ = raw(.set_tid_address, 0, 0, 0);
        unmap_and_exit(th.map_at, th.map_len);
    }
    while (true) _ = raw(.exit, 0, 0, 0);
}

// 等它结束（内核清 tid）、收下返回值、放掉映射
fn reap(th: *Thread, ret: ?*?*anyopaque) void {
    while (true) {
        const tid = #atomic_load(&th.tid, .acquire);
        if (tid == 0) break;
        _ = raw6(Sys.futex as usize, #int_from_ptr(&th.tid), 0, tid, 0, 0, 0); // FUTEX_WAIT（共享的：内核按共享的唤醒）
    }
    if (ret) |r| r.* = if (th.ret == 0) null else #ptr_from_int(*anyopaque, th.ret);
    unmap(th.map_at, th.map_len);
}

export fn pthread_join(t: usize, ret: ?*?*anyopaque) i32 {
    reap(#ptr_from_int(*Thread, t), ret);
    return 0;
}

export fn pthread_detach(t: usize) i32 {
    const th = #ptr_from_int(*Thread, t);
    if (#atomic_cmpxchg(&th.state, 0, 1, .acq_rel, .acquire) != null) reap(th, null); // 已经跑完了：这里收
    return 0;
}

export fn pthread_self() usize {
    return #int_from_ptr(current());
}

// std 只给自己这个线程改名（prctl 的 PR_SET_NAME 只改调用的线程）
export fn pthread_setname_np(t: usize, name: [*:0]const u8) i32 {
    if (t != pthread_self()) return 34; // ERANGE：别的线程的不支持
    return if (call(.prctl, 15, #int_from_ptr(name), 0) < 0) 22 else 0;
}

export fn sched_yield() i32 {
    return int(call(.sched_yield, 0, 0, 0));
}

export fn gettid() i32 {
    return #trunc(i32, raw(.gettid, 0, 0, 0));
}

export fn getpid() i32 {
    return #trunc(i32, raw(.getpid, 0, 0, 0));
}

// ---------------------------------------------------------------- sysconf

export fn sysconf(name: i32) isize {
    if (name == 30) return 4096; // _SC_PAGESIZE
    if (name == 83 or name == 84) { // _SC_NPROCESSORS_CONF / ONLN：这个进程能跑的 CPU 数
        var mask: [128]u8 = undefined;
        for i in [0..128) { mask[i] = 0; }
        const n = raw(.sched_getaffinity, 0, mask.len, #int_from_ptr(&mask));
        if (n <= 0) return 1;
        var count: isize = 0;
        for b in mask[0 .. (n as usize)] { count += #pop_count(b) as isize; }
        return #max(count, 1);
    }
    set_errno(22); // EINVAL
    return -1;
}

// ---------------------------------------------------------------- 给自己发信号（abort）

pub fn raise_default(sig: i32) void {
    var act = abi.KernelAction{}; // SIG_DFL
    _ = raw6(Sys.rt_sigaction as usize, s(sig), #int_from_ptr(&act), 0, abi.sigset_bytes, 0, 0);
    var set = abi.sigset_one(sig);
    _ = raw6(Sys.rt_sigprocmask as usize, abi.sig_unblock, #int_from_ptr(&set), 0, abi.sigset_bytes, 0, 0);
    _ = raw(.tgkill, s(getpid()), s(gettid()), s(sig));
}
