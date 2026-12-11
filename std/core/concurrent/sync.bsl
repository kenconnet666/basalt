//*
锁和等待（std.md 第 2.2 节）。都是全 0 就是没上锁（= .{}，不用 init / deinit）；拿锁返回守卫，紧跟着 defer g.deinit()：

    var m: sync.Mutex = .{};
    {
        var g = m.lock();          // 块结束自动放
        defer g.deinit();
        …
    }
    var stats: sync.Locked(Stats) = .{ .value = .{} };
    var g = stats.lock();
    defer g.deinit();
    g.value.hits += 1;

慢路径都建在 WaitOnAddress（Windows）和 futex（Linux）上，不用 SRWLOCK / pthread_mutex（不保证偏向、接不上调试检查和 Tracy）。
做了：Mutex、SpinLock、TicketLock（公平的自旋锁）、RecursiveMutex、RwLock（写优先）、Condition、Semaphore、WaitGroup、Event、Once、Barrier、Latch、Locked(T)。
锁顺序检查：--sanitize=thread 时 Mutex / SpinLock / RwLock 带 ThreadSanitizer 的锁注解（同 libc++ 的 std::mutex），TSan 认得出
它们是锁——两个锁的先后顺序在不同的地方反了报 lock-order-inversion（潜在的死锁，不用真的死锁），锁带来的先后关系照锁算。
debug 档的持有者检查（Mutex、SpinLock、RwLock 的写锁；同 Zig 的 DebugMutex）：自己锁自己（lock 会死锁；try_lock / lock_timeout 照常给 null）、不是持有者去放都 panic；
持有者是线程（它的一个线程局部变量的地址），release 档里这个字段是 void、不占地方（Mutex 还是 4 字节）。
还没做（std.md 第 2.2 节的表）：ByteLock / BitLock / QueueLock、读优先 / 公平 / 可升级 / 分片的读写锁、
SeqLock / Snapshot、无锁队列；Windows 上的锁顺序检查、Tracy 的锁报告。
*//

import builtin;
import std.core.time;

// ---------------------------------------------------------------- debug 档的持有者

// debug 档：拿着锁的线程（它的 thread_mark 的地址，0 是没人拿着）；release 档是 void、不占地方
fn OwnerT() type {
    if (builtin.mode == .debug) return usize;
    return void;
}
const Owner = OwnerT();

threadlocal var thread_mark: u8 = 0;

fn me() usize {
    return #int_from_ptr(&thread_mark);
}

// 要拿锁了：自己已经拿着就 panic（再等就是自己等自己）
inline fn check_not_mine(owner: *const Owner, what: []const u8) void {
    if (builtin.mode == .debug) {
        if (#atomic_load(owner, .relaxed) == me()) #panic(what);
    }
}

inline fn set_owner(owner: *Owner) void {
    if (builtin.mode == .debug) #atomic_store(owner, me(), .relaxed);
}

// 要放锁了：不是自己拿着的就 panic；是的话清掉
inline fn release_owner(owner: *Owner, what: []const u8) void {
    if (builtin.mode == .debug) {
        if (#atomic_load(owner, .relaxed) != me()) #panic(what);
        #atomic_store(owner, 0, .relaxed);
    }
}

// ---------------------------------------------------------------- 等地址（WaitOnAddress / futex）

// 等 *addr 不是 expect 了（或者被叫醒、超时；可能假醒，调用方要再查）；timeout_ns 是 null 时一直等。超时返回 false（阻塞版的 Io 也用）
pub fn futex_wait(addr: *const u32, expect: u32, timeout_ns: ?u64) bool {
    if (builtin.os == .windows) {
        var e = expect;
        var ms: u32 = 0xFFFFFFFF; // INFINITE
        if (timeout_ns) |t| ms = #min((t + 999999) / 1000000, 0xFFFFFFFE) as u32;
        return WaitOnAddress(addr, &e, 4, ms) != 0;
    } else {
        if (timeout_ns) |t| {
            var ts = Timespec{ .sec = (t / 1000000000) as i64, .nsec = (t % 1000000000) as i64 };
            return syscall(202, addr, 128, expect, &ts, 0, 0) == 0; // FUTEX_WAIT_PRIVATE；超时是 -1（ETIMEDOUT）
        }
        _ = syscall(202, addr, 128, expect, 0, 0, 0);
        return true;
    }
}

// 叫醒等 addr 的：n 个（1 或者全部）
pub fn futex_wake(addr: *const u32, all: bool) void {
    if (builtin.os == .windows) {
        if (all) WakeByAddressAll(addr) else WakeByAddressSingle(addr);
    } else {
        const n: i32 = if (all) 0x7FFFFFFF else 1;
        _ = syscall(202, addr, 129, n, 0, 0, 0); // FUTEX_WAKE_PRIVATE
    }
}

// 截止时间（单调时钟）还剩多少纳秒；过了是 0
fn remaining(deadline: time.Instant) u64 {
    return deadline.since(time.Instant.now()).ns;
}

fn deadline_after(d: time.Duration) time.Instant {
    return .{ .ns = time.Instant.now().ns +| d.ns };
}

// ---------------------------------------------------------------- ThreadSanitizer 的锁注解

// 加锁前后、放锁前后各调一次（compiler-rt 的 tsan_interface.h）；不开 --sanitize=thread 时条件编译期就知道，什么都不生成
const tsan_read: u32 = 1 << 3; // __tsan_mutex_read_lock
const tsan_try: u32 = 1 << 4; // __tsan_mutex_try_lock
const tsan_try_failed: u32 = 1 << 5; // __tsan_mutex_try_lock_failed

fn tsan_pre_lock(l: *anyopaque, flags: u32) void {
    if (builtin.sanitize == .thread) __tsan_mutex_pre_lock(l, flags);
}

fn tsan_post_lock(l: *anyopaque, flags: u32) void {
    if (builtin.sanitize == .thread) __tsan_mutex_post_lock(l, flags, 0);
}

fn tsan_pre_unlock(l: *anyopaque, flags: u32) void {
    if (builtin.sanitize == .thread) _ = __tsan_mutex_pre_unlock(l, flags);
}

fn tsan_post_unlock(l: *anyopaque, flags: u32) void {
    if (builtin.sanitize == .thread) __tsan_mutex_post_unlock(l, flags);
}

extern fn __tsan_mutex_pre_lock(addr: *anyopaque, flags: u32) void;
extern fn __tsan_mutex_post_lock(addr: *anyopaque, flags: u32, recursion: i32) void;
extern fn __tsan_mutex_pre_unlock(addr: *anyopaque, flags: u32) i32;
extern fn __tsan_mutex_post_unlock(addr: *anyopaque, flags: u32) void;

// ---------------------------------------------------------------- Mutex

const unlocked: u32 = 0;
const locked: u32 = 1;
const contended: u32 = 2; // 拿着、还有人在等（放的时候要叫醒）

// 互斥锁（4 字节）：先原子地抢，抢不到自旋一小会儿，再睡（Zig 的 Mutex、parking_lot 一路的做法）
pub const Mutex = struct {
    state: u32 = unlocked,
    owner: Owner = #zero(Owner), // debug 档的持有者

    pub const Guard = struct {
        m: *Mutex,

        pub fn deinit(self: *Guard) void {
            self.m.unlock();
        }
    };

    pub fn lock(self: *Mutex) Guard {
        self.lock_raw();
        return .{ .m = self };
    }

    // 拿锁、不要守卫：自己和 unlock 配对（C 的钩子、Condition.wait_raw 用；一般用 lock）
    pub fn lock_raw(self: *Mutex) void {
        check_not_mine(&self.owner, "Mutex.lock: this thread already holds it (locking it again would wait forever)");
        tsan_pre_lock(self, 0);
        if (#atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) != null) _ = self.lock_slow(null); // 没有期限：一定拿到
        tsan_post_lock(self, 0);
        set_owner(&self.owner);
    }

    pub fn try_lock(self: *Mutex) ?Guard {
        if (!self.try_lock_raw()) return null;
        return Guard{ .m = self };
    }

    // 不等、不要守卫：拿到给 true（自己和 unlock 配对；C 的钩子、RecursiveMutex 用）
    pub fn try_lock_raw(self: *Mutex) bool {
        tsan_pre_lock(self, tsan_try);
        if (#atomic_cmpxchg(&self.state, unlocked, locked, .acquire, .relaxed) != null) {
            tsan_post_lock(self, tsan_try | tsan_try_failed);
            return false;
        }
        tsan_post_lock(self, tsan_try);
        set_owner(&self.owner);
        return true;
    }

    // 等到 d 还没拿到就放弃
    pub fn lock_timeout(self: *Mutex, d: time.Duration) ?Guard {
        tsan_pre_lock(self, tsan_try);
        if (#atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) != null and !self.lock_slow(deadline_after(d))) {
            tsan_post_lock(self, tsan_try | tsan_try_failed);
            return null;
        }
        tsan_post_lock(self, tsan_try);
        set_owner(&self.owner);
        return Guard{ .m = self };
    }

    // 自旋一会儿（对方多半很快就放），再标成有人等、睡；拿到返回 true
    fn lock_slow(self: *Mutex, deadline: ?time.Instant) bool {
        var spins: u32 = 0;
        while (spins < 64) : (spins += 1) {
            if (#atomic_load(&self.state, .relaxed) == unlocked and #atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) == null) return true;
            #spin_hint();
        }
        while (#atomic_rmw(&self.state, .xchg, contended, .acquire) != unlocked) {
            if (deadline) |dl| {
                const left = remaining(dl);
                if (left == 0) return false;
                _ = futex_wait(&self.state, contended, left);
            } else {
                _ = futex_wait(&self.state, contended, null);
            }
        }
        return true;
    }

    // 放锁（一般经守卫的 deinit；不是持有者去放是错的）
    pub fn unlock(self: *Mutex) void {
        release_owner(&self.owner, "Mutex.unlock: this thread doesn't hold it");
        tsan_pre_unlock(self, 0);
        if (#atomic_rmw(&self.state, .xchg, unlocked, .release) == contended) futex_wake(&self.state, false);
        tsan_post_unlock(self, 0);
    }
};

// ---------------------------------------------------------------- SpinLock

// 自旋锁（4 字节）：临界区只有几条指令、持有者不会被换下去时用。先读再抢 + pause + 指数退避，转够次数让出 CPU；不睡
pub const SpinLock = struct {
    state: u32 = unlocked,
    owner: Owner = #zero(Owner), // debug 档的持有者

    pub const Guard = struct {
        l: *SpinLock,

        pub fn deinit(self: *Guard) void {
            release_owner(&self.l.owner, "SpinLock.unlock: this thread doesn't hold it");
            tsan_pre_unlock(self.l, 0);
            #atomic_store(&self.l.state, unlocked, .release);
            tsan_post_unlock(self.l, 0);
        }
    };

    pub fn lock(self: *SpinLock) Guard {
        check_not_mine(&self.owner, "SpinLock.lock: this thread already holds it (locking it again would spin forever)");
        tsan_pre_lock(self, 0);
        defer tsan_post_lock(self, 0);
        var backoff: u32 = 1;
        while (true) {
            if (#atomic_load(&self.state, .relaxed) == unlocked and #atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) == null) break;
            for (0..backoff) |_| #spin_hint();
            if (backoff < 1024) backoff *= 2 else yield_cpu();
        }
        set_owner(&self.owner);
        return .{ .l = self };
    }

    pub fn try_lock(self: *SpinLock) ?Guard {
        tsan_pre_lock(self, tsan_try);
        if (#atomic_cmpxchg(&self.state, unlocked, locked, .acquire, .relaxed) != null) {
            tsan_post_lock(self, tsan_try | tsan_try_failed);
            return null;
        }
        tsan_post_lock(self, tsan_try);
        set_owner(&self.owner);
        return Guard{ .l = self };
    }
};

// ---------------------------------------------------------------- TicketLock

// 公平的自旋锁（8 字节）：取号、等叫到自己的号（先来先得，谁也不会一直抢不到）；临界区要短，持有者被换下去时后面的都得等
pub const TicketLock = struct {
    next: u32 = 0, // 下一个号
    serving: u32 = 0, // 叫到的号
    owner: Owner = #zero(Owner), // debug 档的持有者

    pub const Guard = struct {
        l: *TicketLock,

        pub fn deinit(self: *Guard) void {
            release_owner(&self.l.owner, "TicketLock.unlock: this thread doesn't hold it");
            tsan_pre_unlock(self.l, 0);
            _ = #atomic_rmw(&self.l.serving, .add, 1, .release);
            tsan_post_unlock(self.l, 0);
        }
    };

    pub fn lock(self: *TicketLock) Guard {
        check_not_mine(&self.owner, "TicketLock.lock: this thread already holds it (locking it again would spin forever)");
        tsan_pre_lock(self, 0);
        const my = #atomic_rmw(&self.next, .add, 1, .relaxed);
        var spins: u32 = 0;
        while (#atomic_load(&self.serving, .acquire) != my) {
            #spin_hint();
            spins += 1;
            if (spins >= 1024) {
                spins = 0;
                yield_cpu();
            }
        }
        tsan_post_lock(self, 0);
        set_owner(&self.owner);
        return .{ .l = self };
    }

    // 现在没人拿着、也没人排队时才拿到（不取号排队）
    pub fn try_lock(self: *TicketLock) ?Guard {
        tsan_pre_lock(self, tsan_try);
        const s = #atomic_load(&self.serving, .relaxed);
        if (#atomic_cmpxchg(&self.next, s, s +% 1, .acquire, .relaxed) != null) {
            tsan_post_lock(self, tsan_try | tsan_try_failed);
            return null;
        }
        tsan_post_lock(self, tsan_try);
        set_owner(&self.owner);
        return Guard{ .l = self };
    }
};

// ---------------------------------------------------------------- RecursiveMutex

// 同一个线程能重复拿的锁（16 字节）：接老代码、回调里又进来时用；拿几次就要放几次。新代码先想想能不能不要它
pub const RecursiveMutex = struct {
    m: Mutex = .{},
    holder: usize = 0, // 拿着的线程（它的 thread_mark 的地址），0 是没人
    depth: u32 = 0, // 拿了几次

    pub const Guard = struct {
        r: *RecursiveMutex,

        pub fn deinit(self: *Guard) void {
            self.r.unlock();
        }
    };

    pub fn lock(self: *RecursiveMutex) Guard {
        if (#atomic_load(&self.holder, .relaxed) == me()) { // 自己已经拿着：只加次数
            self.depth += 1;
            return .{ .r = self };
        }
        self.m.lock_raw();
        #atomic_store(&self.holder, me(), .relaxed);
        self.depth = 1;
        return .{ .r = self };
    }

    pub fn try_lock(self: *RecursiveMutex) ?Guard {
        if (#atomic_load(&self.holder, .relaxed) == me()) {
            self.depth += 1;
            return Guard{ .r = self };
        }
        if (!self.m.try_lock_raw()) return null;
        #atomic_store(&self.holder, me(), .relaxed);
        self.depth = 1;
        return Guard{ .r = self };
    }

    // 放一次（一般经守卫的 deinit）；放完最后一次才真的放锁
    pub fn unlock(self: *RecursiveMutex) void {
        if (#atomic_load(&self.holder, .relaxed) != me()) #panic("RecursiveMutex.unlock: this thread doesn't hold it");
        self.depth -= 1;
        if (self.depth > 0) return;
        #atomic_store(&self.holder, 0, .relaxed);
        self.m.unlock();
    }
};

fn yield_cpu() void {
    if (builtin.os == .windows) {
        _ = SwitchToThread();
    } else {
        _ = sched_yield();
    }
}

// ---------------------------------------------------------------- RwLock

const writer: u32 = 0x80000000; // state 的最高位：写者拿着；低位：读者的个数

// 读写锁，写优先：有写者在等时新来的读者先等，写者不会被源源不断的读者饿死
pub const RwLock = struct {
    state: u32 = 0,
    writers_waiting: u32 = 0,
    owner: Owner = #zero(Owner), // debug 档：拿着写锁的线程

    pub const ReadGuard = struct {
        l: *RwLock,

        pub fn deinit(self: *ReadGuard) void {
            self.l.unlock_read();
        }
    };

    pub const WriteGuard = struct {
        l: *RwLock,

        pub fn deinit(self: *WriteGuard) void {
            self.l.unlock_write();
        }
    };

    pub fn read(self: *RwLock) ReadGuard {
        self.read_raw();
        return .{ .l = self };
    }

    // 拿读锁、不要守卫：自己和 unlock_read 配对（C 的钩子用；一般用 read）
    pub fn read_raw(self: *RwLock) void {
        tsan_pre_lock(self, tsan_read);
        defer tsan_post_lock(self, tsan_read);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & writer == 0 and #atomic_load(&self.writers_waiting, .relaxed) == 0) {
                if (#atomic_cmpxchg_weak(&self.state, s, s + 1, .acquire, .relaxed) == null) break;
                continue;
            }
            _ = futex_wait(&self.state, s, null);
        }
    }

    // 放读锁（一般经 ReadGuard 的 deinit）
    pub fn unlock_read(self: *RwLock) void {
        tsan_pre_unlock(self, tsan_read);
        const left = #atomic_rmw(&self.state, .sub, 1, .release) - 1;
        if (left == 0) futex_wake(&self.state, true); // 最后一个读者走了：叫醒等着的写者
        tsan_post_unlock(self, tsan_read);
    }

    pub fn try_read(self: *RwLock) ?ReadGuard {
        tsan_pre_lock(self, tsan_read | tsan_try);
        const s = #atomic_load(&self.state, .relaxed);
        if (s & writer != 0 or #atomic_load(&self.writers_waiting, .relaxed) != 0 or #atomic_cmpxchg(&self.state, s, s + 1, .acquire, .relaxed) != null) {
            tsan_post_lock(self, tsan_read | tsan_try | tsan_try_failed);
            return null;
        }
        tsan_post_lock(self, tsan_read | tsan_try);
        return ReadGuard{ .l = self };
    }

    pub fn write(self: *RwLock) WriteGuard {
        self.write_raw();
        return .{ .l = self };
    }

    // 拿写锁、不要守卫：自己和 unlock_write 配对（C 的钩子用；一般用 write）
    pub fn write_raw(self: *RwLock) void {
        check_not_mine(&self.owner, "RwLock.write: this thread already holds the write lock (locking it again would wait forever)");
        defer set_owner(&self.owner);
        tsan_pre_lock(self, 0);
        defer tsan_post_lock(self, 0);
        _ = #atomic_rmw(&self.writers_waiting, .add, 1, .relaxed);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s == 0 and #atomic_cmpxchg_weak(&self.state, 0, writer, .acquire, .relaxed) == null) break;
            if (s != 0) _ = futex_wait(&self.state, s, null);
        }
        _ = #atomic_rmw(&self.writers_waiting, .sub, 1, .relaxed);
    }

    // 放写锁（一般经 WriteGuard 的 deinit）
    pub fn unlock_write(self: *RwLock) void {
        release_owner(&self.owner, "RwLock.unlock_write: this thread doesn't hold the write lock");
        tsan_pre_unlock(self, 0);
        #atomic_store(&self.state, 0, .release);
        futex_wake(&self.state, true);
        tsan_post_unlock(self, 0);
    }

    pub fn try_write(self: *RwLock) ?WriteGuard {
        tsan_pre_lock(self, tsan_try);
        if (#atomic_cmpxchg(&self.state, 0, writer, .acquire, .relaxed) != null) {
            tsan_post_lock(self, tsan_try | tsan_try_failed);
            return null;
        }
        tsan_post_lock(self, tsan_try);
        set_owner(&self.owner);
        return WriteGuard{ .l = self };
    }
};

// ---------------------------------------------------------------- Condition

// 配 Mutex 等一个条件。wait 返回后要自己再查条件（可能假醒）；wait_until 带条件的写法内部循环
pub const Condition = struct {
    seq: u32 = 0,

    // 放开 g 的锁、睡到被 signal / broadcast，再拿回锁
    pub fn wait(self: *Condition, g: *Mutex.Guard) void {
        _ = self.wait_raw(g.m, null);
    }

    // 同 wait，最多等 d；超时返回 false
    pub fn wait_timeout(self: *Condition, g: *Mutex.Guard, d: time.Duration) bool {
        return self.wait_raw(g.m, d.ns);
    }

    //*
    同 wait / wait_timeout，锁是调用方自己拿着的 m（没有 Guard：C 的钩子 bs_cond_wait 用）
    @param ns 最多等几纳秒，null 是一直等
    @return 超时了是 false
    *//
    pub fn wait_raw(self: *Condition, m: *Mutex, ns: ?u64) bool {
        const s = #atomic_load(&self.seq, .relaxed);
        m.unlock();
        const woke = futex_wait(&self.seq, s, ns);
        m.lock_raw();
        return woke;
    }

    // 等到 ready() 成立（拿着锁查；不成立就等）
    pub fn wait_until(self: *Condition, g: *Mutex.Guard, ready: Fn() bool) void {
        while (!ready()) self.wait(g);
    }

    // 叫醒一个在等的
    pub fn signal(self: *Condition) void {
        _ = #atomic_rmw(&self.seq, .add, 1, .release);
        futex_wake(&self.seq, false);
    }

    // 叫醒全部在等的
    pub fn broadcast(self: *Condition) void {
        _ = #atomic_rmw(&self.seq, .add, 1, .release);
        futex_wake(&self.seq, true);
    }
};

// ---------------------------------------------------------------- Semaphore / WaitGroup / Event / Latch / Barrier / Once

// 计数信号量：最多 N 个同时进（count 是起始的个数）
pub const Semaphore = struct {
    count: u32 = 0,

    pub fn acquire(self: *Semaphore) void {
        while (true) {
            const c = #atomic_load(&self.count, .relaxed);
            if (c > 0) {
                if (#atomic_cmpxchg_weak(&self.count, c, c - 1, .acquire, .relaxed) == null) return;
                continue;
            }
            _ = futex_wait(&self.count, 0, null);
        }
    }

    pub fn try_acquire(self: *Semaphore) bool {
        const c = #atomic_load(&self.count, .relaxed);
        return c > 0 and #atomic_cmpxchg(&self.count, c, c - 1, .acquire, .relaxed) == null;
    }

    pub fn release(self: *Semaphore, n: u32) void {
        _ = #atomic_rmw(&self.count, .add, n, .release);
        futex_wake(&self.count, n > 1);
    }
};

// 等一组事做完（同 Go）：add(n)、每件做完 done()、wait() 等到全部做完
pub const WaitGroup = struct {
    pending: u32 = 0,

    pub fn add(self: *WaitGroup, n: u32) void {
        _ = #atomic_rmw(&self.pending, .add, n, .relaxed);
    }

    pub fn done(self: *WaitGroup) void {
        if (#atomic_rmw(&self.pending, .sub, 1, .acq_rel) == 1) futex_wake(&self.pending, true);
    }

    pub fn wait(self: *WaitGroup) void {
        while (true) {
            const n = #atomic_load(&self.pending, .acquire);
            if (n == 0) return;
            _ = futex_wait(&self.pending, n, null);
        }
    }
};

// 信号：set 以后 wait 的都放行；auto_reset 的每次 set 只放行一个（放行后自动复位）
pub const Event = struct {
    signaled: u32 = 0,
    auto_reset: bool = false,

    pub fn set(self: *Event) void {
        #atomic_store(&self.signaled, 1, .release);
        futex_wake(&self.signaled, !self.auto_reset);
    }

    pub fn reset(self: *Event) void {
        #atomic_store(&self.signaled, 0, .relaxed);
    }

    pub fn is_set(self: *Event) bool {
        return #atomic_load(&self.signaled, .acquire) == 1;
    }

    pub fn wait(self: *Event) void {
        while (true) {
            if (self.auto_reset) {
                if (#atomic_cmpxchg_weak(&self.signaled, 1, 0, .acquire, .relaxed) == null) return;
            } else if (#atomic_load(&self.signaled, .acquire) == 1) {
                return;
            }
            _ = futex_wait(&self.signaled, 0, null);
        }
    }

    // 最多等 d；超时返回 false
    pub fn wait_timeout(self: *Event, d: time.Duration) bool {
        const dl = deadline_after(d);
        while (true) {
            if (self.auto_reset) {
                if (#atomic_cmpxchg_weak(&self.signaled, 1, 0, .acquire, .relaxed) == null) return true;
            } else if (#atomic_load(&self.signaled, .acquire) == 1) {
                return true;
            }
            const left = remaining(dl);
            if (left == 0) return false;
            _ = futex_wait(&self.signaled, 0, left);
        }
    }
};

// 一次性的倒数：数到 0 放行，之后一直放行
pub const Latch = struct {
    count: u32,

    pub fn count_down(self: *Latch) void {
        if (#atomic_rmw(&self.count, .sub, 1, .acq_rel) == 1) futex_wake(&self.count, true);
    }

    pub fn wait(self: *Latch) void {
        while (true) {
            const n = #atomic_load(&self.count, .acquire);
            if (n == 0) return;
            _ = futex_wait(&self.count, n, null);
        }
    }
};

// 可重复用的屏障：parties 个线程都到了再一起走；wait 返回这是第几轮
pub const Barrier = struct {
    parties: u32,
    arrived: u32 = 0,
    round: u32 = 0,

    pub fn wait(self: *Barrier) u32 {
        const r = #atomic_load(&self.round, .acquire);
        if (#atomic_rmw(&self.arrived, .add, 1, .acq_rel) + 1 == self.parties) {
            #atomic_store(&self.arrived, 0, .relaxed);
            _ = #atomic_rmw(&self.round, .add, 1, .release); // 最后一个到的开下一轮、叫醒全部
            futex_wake(&self.round, true);
            return r;
        }
        while (#atomic_load(&self.round, .acquire) == r) _ = futex_wait(&self.round, r, null);
        return r;
    }
};

const once_new: u32 = 0;
const once_running: u32 = 1;
const once_done: u32 = 2;

// 只做一次的初始化：几个线程同时 call 时只有一个跑 f，别的等它跑完
pub const Once = struct {
    state: u32 = once_new,

    pub fn call(self: *Once, f: Fn() void) void {
        if (#atomic_load(&self.state, .acquire) == once_done) return;
        if (#atomic_cmpxchg(&self.state, once_new, once_running, .acquire, .acquire) == null) {
            f();
            #atomic_store(&self.state, once_done, .release);
            futex_wake(&self.state, true);
            return;
        }
        while (true) {
            const s = #atomic_load(&self.state, .acquire);
            if (s == once_done) return;
            _ = futex_wait(&self.state, s, null);
        }
    }
};

// ---------------------------------------------------------------- 带数据的锁

// 锁和它保护的数据放在一起，拿到守卫才碰得到 g.value；锁的种类是第二个参数（默认 Mutex，也可以 SpinLock）
pub const Locked(T: type, L: type = Mutex) = struct {
    value: T,
    l: L = .{},

    pub const Guard = struct {
        value: *T,
        inner: L.Guard,

        pub fn deinit(self: *Guard) void {
            self.inner.deinit();
        }
    };

    pub fn lock(self: *Self) Guard {
        return .{ .value = &self.value, .inner = self.l.lock() };
    }
};

// 带数据的读写锁：read() 给只读的 g.value，write() 给能改的
pub const RwLocked(T: type) = struct {
    value: T,
    l: RwLock = .{},

    pub const ReadGuard = struct {
        value: *const T,
        inner: RwLock.ReadGuard,

        pub fn deinit(self: *ReadGuard) void {
            self.inner.deinit();
        }
    };

    pub const WriteGuard = struct {
        value: *T,
        inner: RwLock.WriteGuard,

        pub fn deinit(self: *WriteGuard) void {
            self.inner.deinit();
        }
    };

    pub fn read(self: *Self) ReadGuard {
        return .{ .value = &self.value, .inner = self.l.read() };
    }

    pub fn write(self: *Self) WriteGuard {
        return .{ .value = &self.value, .inner = self.l.write() };
    }
};

// Windows（WaitOnAddress 在 synchronization 库里，链接时带上）
extern fn WaitOnAddress(addr: *const u32, compare: *const u32, size: usize, ms: u32) i32;
extern fn WakeByAddressSingle(addr: *const u32) void;
extern fn WakeByAddressAll(addr: *const u32) void;
extern fn SwitchToThread() i32;

// Linux
const Timespec = struct { sec: i64, nsec: i64 };
extern fn syscall(n: i64, ...) i64;
extern fn sched_yield() i32;
