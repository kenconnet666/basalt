//! 线程（pthread 的那几个，照 musl 的 pthread_create.c / clone.s）、时间、sysconf。
//! 一个线程一段映射：[保护页][栈][TLS 块][Thread]；clone 带 SETTLS（fs 指向它的 TLS 块，fs:8 是 Thread）、
//! CHILD_CLEARTID（线程结束时内核把 tid 清零、唤醒等它的）。分离的线程结束时自己放掉映射（先 set_tid_address(0)，再在汇编里
//! munmap、exit：放掉以后不能再碰栈）。

import .sys.{Sys, call, raw, raw6, int, s, p, map, unmap, set_errno, tls_bytes, tls_place, thread_pointer, align_up};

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

fn tcb() *[2]usize {
    return #ptr_from_int(*[2]usize, thread_pointer());
}

pub fn init_main() void {
    main_thread.tid = #trunc(u32, raw(.gettid, 0, 0, 0) as usize);
    tcb()[1] = #int_from_ptr(&main_thread);
}

pub fn current() *Thread {
    return #ptr_from_int(*Thread, tcb()[1]);
}

// pthread_attr_t：只用第一个字（栈的大小，0 是默认）
const default_stack: usize = 8 << 20;
const guard: usize = 4096;

export fn pthread_attr_init(attr: *[7]u64) i32 {
    for i in [0..7) { attr[i] = 0; }
    return 0;
}

export fn pthread_attr_destroy(attr: *[7]u64) i32 {
    _ = attr;
    return 0;
}

export fn pthread_attr_setstacksize(attr: *[7]u64, size: usize) i32 {
    if (size < 16384) return 22; // EINVAL
    attr[0] = size;
    return 0;
}

// CLONE_VM | FS | FILES | SIGHAND | THREAD | SYSVSEM | SETTLS | PARENT_SETTID | CHILD_CLEARTID
const thread_flags: usize = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x40000 | 0x80000 | 0x100000 | 0x200000;

export fn pthread_create(out: *usize, attr: ?*const [7]u64, start: *fn (?*anyopaque) ?*anyopaque, arg: ?*anyopaque) i32 {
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
    #ptr_from_int(*[2]usize, tp)[1] = #int_from_ptr(th);
    const r = clone(thread_flags, top, #int_from_ptr(&th.tid), #int_from_ptr(&th.tid), tp, #int_from_ptr(th), thread_entry());
    if (r < 0) {
        unmap(at, len);
        return #trunc(i32, -r);
    }
    out.* = #int_from_ptr(th);
    return 0;
}

// clone 以后子线程在新栈上、还在这段汇编里：清 rbp、压一个 0 当返回地址再跳到 entry(arg)（栈回溯到这里为止：不会按父线程的帧接着往上算），不回来。父线程拿到 tid 照常返回
pub fn clone(flags: usize, stack: usize, ptid: usize, ctid: usize, tls: usize, arg: usize, entry: usize) isize {
    return #asm(
        \\syscall
        \\testq %rax, %rax
        \\jnz 1f
        \\xorl %ebp, %ebp
        \\movq %r9, %rdi
        \\pushq $0
        \\jmpq *%r12
        \\1:
        , .{
            .out = .{ "={rax}", isize },
            .in = .{ .{ "{rax}", Sys.clone as usize }, .{ "{rdi}", flags }, .{ "{rsi}", stack }, .{ "{rdx}", ptid }, .{ "{r10}", ctid }, .{ "{r8}", tls }, .{ "{r9}", arg }, .{ "{r12}", entry } },
            .clobber = .{ "rcx", "r11", "memory" },
        });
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
    if (#atomic_cmpxchg(&th.state, 0, 2, .acq_rel, .acquire) != null) { // 分离了：自己放掉
        _ = raw(.set_tid_address, 0, 0, 0);
        unmap_and_exit(th.map_at, th.map_len);
    }
    while (true) _ = raw(.exit, 0, 0, 0);
}

fn unmap_and_exit(at: usize, len: usize) noreturn {
    #asm(
        \\movl $11, %eax
        \\syscall
        \\xorl %edi, %edi
        \\movl $60, %eax
        \\syscall
        \\ud2
        , .{ .in = .{ .{ "{rdi}", at }, .{ "{rsi}", len } }, .clobber = .{ "rax", "rcx", "r11", "memory" } });
    unreachable;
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
    var act = [4]usize{ 0, 0, 0, 0 }; // 内核的 k_sigaction：SIG_DFL
    _ = raw6(Sys.rt_sigaction as usize, s(sig), #int_from_ptr(&act), 0, 8, 0, 0);
    var set: u64 = (1 as u64) << ((sig - 1) as u6);
    _ = raw6(Sys.rt_sigprocmask as usize, 1, #int_from_ptr(&set), 0, 8, 0, 0); // SIG_UNBLOCK
    _ = raw(.tgkill, s(getpid()), s(gettid()), s(sig));
}
