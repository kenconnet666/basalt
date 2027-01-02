//*
锁和等待（std.md 第 2.2 节）。全 0 表示未上锁。同步回调退出后立即解锁，不把数据指针带到回调外。

    var m: sync.Mutex = .{};
    m.with_lock(|| => { update(); });
    var stats: sync.Locked(Stats) = .{ .value = .{} };
    stats.with_lock(|s| => { s.hits += 1; });

慢路径都建在 WaitOnAddress（Windows）和 futex（Linux）上，不用 SRWLOCK / pthread_mutex（不保证偏向、接不上调试检查和 Tracy）。
做了：Mutex、ByteLock（1 字节）、BitLock（借一位）、SpinLock、TicketLock（公平的自旋锁）、QueueLock（MCS）、RecursiveMutex、
读写锁 RwLock（写优先）/ ReaderRwLock（读优先）/ FairRwLock（先来先得）/ UpgradableRwLock / ShardedRwLock、SeqLock(T)、Snapshot(T)（QSBR）、
Condition、Semaphore、WaitGroup、Event、Once、Lazy(T)、Barrier、Latch、Locked(T)、RwLocked(T)。
锁顺序检查：--sanitize=thread 时 Mutex / SpinLock / RwLock 带 ThreadSanitizer 的锁注解（同 libc++ 的 std::mutex），TSan 认得出
它们是锁——两个锁的先后顺序在不同的地方反了报 lock-order-inversion（潜在的死锁，不用真的死锁），锁带来的先后关系照锁算。
debug 档的持有者检查（Mutex、SpinLock、RwLock 的写锁；同 Zig 的 DebugMutex）：自己锁自己（lock 会死锁；try_lock / lock_timeout 照常给 null）、不是持有者去放都 panic；
持有者是线程（它的一个线程局部变量的地址），release 档里这个字段是 void、不占地方（Mutex 还是 4 字节）。
无锁结构（MpmcQueue、SpscRing、MpscQueue、AtomicStack）在 lockfree.bsl、从这里转出去。
还没做：Windows 上的锁顺序检查、Tracy 的锁报告。
*//

import builtin;
import std.core.time;
import std.core.mem;
import std.core.atomic.{CachePadded};
import std.sys; // sys.warn：std.diag.log 在上面一层
import std.thread.lockhooks; // 加锁、放锁前后：TSan 的注解、Tracy

// 无锁结构在 lockfree.bsl（不拿锁、不睡，和这里不共用东西），从这里转出去：sync.MpmcQueue 这些
pub import .lockfree.{MpmcQueue, SpscRing, MpscQueue, AtomicStack};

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
@inline(.always)
fn check_not_mine(owner: *const Owner, what: []const u8) void {
    if (builtin.mode == .debug) {
        if (#atomic_load(owner, .relaxed) == me()) #panic(what);
    }
}

@inline(.always)
fn set_owner(owner: *Owner) void {
    if (builtin.mode == .debug) {
        #atomic_store(owner, me(), .relaxed);
        held += 1;
    }
}

// 要放锁了：不是自己拿着的就 panic；是的话清掉
@inline(.always)
fn release_owner(owner: *Owner, what: []const u8) void {
    if (builtin.mode == .debug) {
        if (#atomic_load(owner, .relaxed) != me()) #panic(what);
        #atomic_store(owner, 0, .relaxed);
        held -= 1;
    }
}

// debug 档：这个线程现在拿着几把锁（读锁也算）、进事件循环以前就拿着几把
threadlocal var held: i32 = 0;
threadlocal var held_outside: i32 = 0;
// debug 档：在事件循环里面（跑着的是协程）；等线程的锁、条件等得太久说过一次了
threadlocal var in_loop: bool = false;
var told_loop_waits: bool = false;

@inline(.always)
fn note_read(n: i32) void {
    if (builtin.mode == .debug) held += n;
}

/// 事件循环开始跑（evented、sim 的 run）；离开时把返回的交给 leave_loop
pub fn enter_loop() i32 {
    if (builtin.mode != .debug) return 0;
    const outer = held_outside;
    held_outside = held;
    in_loop = true;
    return outer;
}

pub fn leave_loop(outer: i32) void {
    if (builtin.mode == .debug) {
        held_outside = outer;
        in_loop = false; // 循环里再开一个循环的不多见：少说一句，不会说错
    }
}

/// 协程要等了（等 IO、让出）：还拿着线程锁的 panic。这个线程上的下一个协程再要这把锁，就是整个循环停住等自己——
/// 只有几个请求撞在一起时才停，平时看不出来，所以第一次就说
pub fn check_free_to_wait() void {
    if (builtin.mode == .debug) {
        if (held > held_outside) #panic(
            "this coroutine waits (for IO, or to let others run) while it holds a lock of std.thread.sync: the next coroutine on this thread that wants the lock would stop them all; let go of it first, or use io.Mutex / io.RwLock ('lock.write(req.fs)', 'lock.write(io.current())')"
        );
    }
}

// ---------------------------------------------------------------- 等地址（WaitOnAddress / futex）

// 等 *addr 不是 expect 了（或者被叫醒、超时；可能假醒，调用方要再查）；timeout_ns 是 null 时一直等。超时返回 false（阻塞版的 Io 也用）
// 按系统：wait_address.windows.bsl（WaitOnAddress）、wait_address.posix.bsl（Linux 的 futex、macOS 的 __ulock）
pub fn futex_wait(addr: *const u32, expect: u32, timeout_ns: ?u64) bool {
    // 协程里等线程的条件、信号量、事件：整个循环跟着停。先等 1 秒，没等到说一声（只说一次，只有 debug 档）再接着等
    if (builtin.mode == .debug) if (in_loop and timeout_ns == null and !told_loop_waits) {
        if (os_wait_address(addr, expect, 1_000_000_000)) return true;
        told_loop_waits = true;
        sys.warn(
            "a coroutine has waited 1 s on a lock, a condition or an event of std.thread.sync: every other coroutine of this thread stands still meanwhile (forever, when one of them is to wake it); io.Mutex, io.Condition, io.Semaphore, io.Event let them run"
        );
    };
    return os_wait_address(addr, expect, timeout_ns);
}

// 叫醒等 addr 的：n 个（1 或者全部）
pub fn futex_wake(addr: *const u32, all: bool) void {
    os_wake_address(addr, all);
}

// 截止时间（单调时钟）还剩多少纳秒；过了是 0
fn remaining(deadline: time.Instant) u64 {
    return deadline.left().ns;
}

fn deadline_after(d: time.Duration) time.Instant {
    return time.Instant.now() + d;
}

// ---------------------------------------------------------------- Mutex

const unlocked: u32 = 0;
const locked: u32 = 1;
const contended: u32 = 2; // 拿着、还有人在等（放的时候要叫醒）

fn run_locked(m: *$L, body: Fn() $R) R {
    var guard = m.lock();
    defer guard.deinit();
    return body();
}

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

    // 回调提前返回时也会在调用方继续执行前解锁；回调的返回值带出来：const n = lock.with_lock(|| => list.len);
    pub fn with_lock(self: *Mutex, body: Fn() $R) R {
        return run_locked(self, body);
    }

    pub fn lock(self: *Mutex) Guard {
        self.lock_raw();
        return .{ .m = self };
    }

    // 拿锁、不要守卫：自己和 unlock 配对（C 的钩子、Condition.wait_raw 用；一般用 lock）
    pub fn lock_raw(self: *Mutex) void {
        check_not_mine(&self.owner, "Mutex.lock: this thread already holds it (locking it again would wait forever)");
        lockhooks.pre_lock(self, 0);
        if (#atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) != null) _ = self.lock_slow(null); // 没有期限：一定拿到
        lockhooks.post_lock(self, 0);
        set_owner(&self.owner);
    }

    pub fn try_lock(self: *Mutex) ?Guard {
        if (!self.try_lock_raw()) return null;
        return Guard{ .m = self };
    }

    // 不等、不要守卫：拿到给 true（自己和 unlock 配对；C 的钩子、RecursiveMutex 用）
    pub fn try_lock_raw(self: *Mutex) bool {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        if (#atomic_cmpxchg(&self.state, unlocked, locked, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return false;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        set_owner(&self.owner);
        return true;
    }

    // 等到 d 还没拿到就放弃
    pub fn lock_timeout(self: *Mutex, d: time.Duration) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        if (#atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) != null
                and !self.lock_slow(deadline_after(d))) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        set_owner(&self.owner);
        return Guard{ .m = self };
    }

    // 自旋一会儿（对方多半很快就放），再标成有人等、睡；拿到返回 true
    fn lock_slow(self: *Mutex, deadline: ?time.Instant) bool {
        var spins: u32 = 0;
        while (spins < 64) : (spins += 1) {
            if (#atomic_load(&self.state, .relaxed) == unlocked
                    and #atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) == null)
                return true;
            #spin_hint();
        }
        while (#atomic_rmw(&self.state, .xchg, contended, .acquire) != unlocked) {
            if (deadline != null) {
                const left = remaining(deadline);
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
        lockhooks.pre_unlock(self, 0);
        if (#atomic_rmw(&self.state, .xchg, unlocked, .release) == contended) futex_wake(&self.state, false);
        lockhooks.post_unlock(self, 0);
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
            lockhooks.pre_unlock(self.l, 0);
            #atomic_store(&self.l.state, unlocked, .release);
            lockhooks.post_unlock(self.l, 0);
        }
    };

    // 回调提前返回时也会在调用方继续执行前解锁。
    pub fn with_lock(self: *SpinLock, body: Fn() $R) R {
        return run_locked(self, body);
    }

    pub fn lock(self: *SpinLock) Guard {
        check_not_mine(
            &self.owner, "SpinLock.lock: this thread already holds it (locking it again would spin forever)"
        );
        lockhooks.pre_lock(self, 0);
        var backoff: u32 = 1;
        while (true) {
            if (#atomic_load(&self.state, .relaxed) == unlocked
                    and #atomic_cmpxchg_weak(&self.state, unlocked, locked, .acquire, .relaxed) == null)
                break;
            for _ in [0..backoff) { #spin_hint(); }
            if (backoff < 1024) backoff *= 2 else sys.yield_cpu();
        }
        set_owner(&self.owner);
        lockhooks.post_lock(self, 0);
        return .{ .l = self };
    }

    pub fn try_lock(self: *SpinLock) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        if (#atomic_cmpxchg(&self.state, unlocked, locked, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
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
            lockhooks.pre_unlock(self.l, 0);
            _ = #atomic_rmw(&self.l.serving, .add, 1, .release);
            lockhooks.post_unlock(self.l, 0);
        }
    };

    // 回调提前返回时也会在调用方继续执行前解锁。
    pub fn with_lock(self: *TicketLock, body: Fn() $R) R {
        return run_locked(self, body);
    }

    pub fn lock(self: *TicketLock) Guard {
        check_not_mine(
            &self.owner, "TicketLock.lock: this thread already holds it (locking it again would spin forever)"
        );
        lockhooks.pre_lock(self, 0);
        const my = #atomic_rmw(&self.next, .add, 1, .relaxed);
        var spins: u32 = 0;
        while (#atomic_load(&self.serving, .acquire) != my) {
            #spin_hint();
            spins += 1;
            if (spins >= 1024) {
                spins = 0;
                sys.yield_cpu();
            }
        }
        lockhooks.post_lock(self, 0);
        set_owner(&self.owner);
        return .{ .l = self };
    }

    // 现在没人拿着、也没人排队时才拿到（不取号排队）
    pub fn try_lock(self: *TicketLock) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        const s = #atomic_load(&self.serving, .relaxed);
        if (#atomic_cmpxchg(&self.next, s, s +% 1, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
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

    // 回调提前返回时也会在调用方继续执行前解锁。
    pub fn with_lock(self: *RecursiveMutex, body: Fn() $R) R {
        return run_locked(self, body);
    }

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

// ---------------------------------------------------------------- 停车表（ByteLock / BitLock 睡在这里）

// 锁的那个字节 / 那一位没法直接交给 futex（只认 4 字节）：按地址散列到一张全局的表，睡在桶的序号上
// （同 WebKit 的 ParkingLot，简化成每桶一个序号和等待者的个数；两个平台同一套）。叫醒是叫醒全桶：同桶别的锁的等待者
// 醒来再查一遍又睡回去，不会丢。不丢唤醒靠两边都是 seq_cst：等的人先登记、再看锁，放锁的人先改锁、再看登记
const ParkBucket = struct {
    seq: u32 = 0,
    waiters: u32 = 0,
};

var park_table: [64]CachePadded(ParkBucket) = #zero([64]CachePadded(ParkBucket));

fn park_bucket(addr: usize) *ParkBucket {
    const h = (addr as u64) *% 0x9E3779B97F4A7C15;
    return &park_table[(h >> 58) as usize].value;
}

// *word 还是 seen 就睡（到被 unpark、超时或者假醒）；过了期限返回 false
fn park(T: type, word: *const T, seen: T, deadline: ?time.Instant) bool {
    const b = park_bucket(#int_from_ptr(word));
    _ = #atomic_rmw(&b.waiters, .add, 1, .seq_cst);
    const woke = wait_in_bucket(T, word, seen, deadline, b);
    _ = #atomic_rmw(&b.waiters, .sub, 1, .relaxed);
    return woke;
}

fn wait_in_bucket(T: type, word: *const T, seen: T, deadline: ?time.Instant, b: *ParkBucket) bool {
    const seq = #atomic_load(&b.seq, .seq_cst);
    if (#atomic_load(word, .seq_cst) != seen) return true;
    if (deadline != null) {
        const left = remaining(deadline);
        if (left == 0) return false;
        _ = futex_wait(&b.seq, seq, left);
        return remaining(deadline) > 0;
    }
    _ = futex_wait(&b.seq, seq, null);
    return true;
}

// 叫醒睡在 addr 的桶上的（桶里没人等就只是读一下）
fn unpark(addr: usize) void {
    const b = park_bucket(addr);
    if (#atomic_load(&b.waiters, .seq_cst) == 0) return;
    _ = #atomic_rmw(&b.seq, .add, 1, .seq_cst);
    futex_wake(&b.seq, true);
}

// ---------------------------------------------------------------- ByteLock

const byte_locked: u8 = 1;
const byte_parked: u8 = 2; // 可能有人睡在停车表上（放锁时要叫）

// 1 字节的锁：每个对象一把、对象很多时用（同 WebKit 的 WTF::Lock）。抢不到自旋一会儿，再标上“有人睡”、睡在停车表上；
// 没有 debug 档的持有者检查（放不下；要查用 Mutex）
pub const ByteLock = struct {
    state: u8 = 0,

    pub const Guard = struct {
        l: *ByteLock,

        pub fn deinit(self: *Guard) void {
            self.l.unlock();
        }
    };

    // 回调提前返回时也会在调用方继续执行前解锁。
    pub fn with_lock(self: *ByteLock, body: Fn() $R) R {
        return run_locked(self, body);
    }

    pub fn lock(self: *ByteLock) Guard {
        lockhooks.pre_lock(self, 0);
        if (#atomic_cmpxchg_weak(&self.state, 0, byte_locked, .acquire, .relaxed) != null) _ = self.lock_slow(null);
        lockhooks.post_lock(self, 0);
        return .{ .l = self };
    }

    pub fn try_lock(self: *ByteLock) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        const s = #atomic_load(&self.state, .relaxed);
        if (s & byte_locked != 0 or #atomic_cmpxchg(&self.state, s, s | byte_locked, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        return Guard{ .l = self };
    }

    // 等到 d 还没拿到就放弃
    pub fn lock_timeout(self: *ByteLock, d: time.Duration) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        if (#atomic_cmpxchg_weak(&self.state, 0, byte_locked, .acquire, .relaxed) != null
                and !self.lock_slow(deadline_after(d))) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        return Guard{ .l = self };
    }

    fn lock_slow(self: *ByteLock, deadline: ?time.Instant) bool {
        var spins: u32 = 0;
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & byte_locked == 0) { // 没人拿着：抢（“有人睡”的标记留着）
                if (#atomic_cmpxchg_weak(&self.state, s, s | byte_locked, .acquire, .relaxed) == null) return true;
                continue;
            }
            if (spins < 64 and s & byte_parked == 0) {
                spins += 1;
                #spin_hint();
                continue;
            }
            if (s & byte_parked == 0
                    and #atomic_cmpxchg_weak(&self.state, s, s | byte_parked, .relaxed, .relaxed) != null)
                continue;
            if (!park(u8, &self.state, byte_locked | byte_parked, deadline)) return false;
        }
    }

    // 放锁（一般经守卫的 deinit）；有人睡着就叫醒（醒来的抢，抢不到的再标上、睡回去）
    pub fn unlock(self: *ByteLock) void {
        lockhooks.pre_unlock(self, 0);
        if (#atomic_rmw(&self.state, .xchg, 0, .seq_cst) & byte_parked != 0) unpark(#int_from_ptr(&self.state));
        lockhooks.post_unlock(self, 0);
    }
};

// ---------------------------------------------------------------- BitLock

//*
借现成整数里的一位当锁（0 字节）：句柄、标志字里平时不用的一位。那一位要一直留给锁；别的位照常可以原子地改。
等的睡在停车表上；没有“有人睡”的位，放锁时看桶里有没有等待者（多读一条共享的缓存行）。

    sync.BitLock(u64, 63).with_lock(&handle.bits, || => { update(); });
*//
pub const BitLock(T: type, bit: u8) = struct {
    const mask: T = (1 as T) << bit;

    pub const Guard = struct {
        word: *T,

        pub fn deinit(self: *Guard) void {
            lockhooks.pre_unlock(self.word, 0);
            _ = #atomic_rmw(self.word, .and_, ~mask, .seq_cst);
            unpark(#int_from_ptr(self.word));
            lockhooks.post_unlock(self.word, 0);
        }
    };

    pub fn with_lock(word: *T, body: Fn() $R) R {
        var guard = lock(word);
        defer guard.deinit();
        return body();
    }

    pub fn lock(word: *T) Guard {
        lockhooks.pre_lock(word, 0);
        _ = lock_word(word, null);
        lockhooks.post_lock(word, 0);
        return .{ .word = word };
    }

    pub fn try_lock(word: *T) ?Guard {
        lockhooks.pre_lock(word, lockhooks.try_lock);
        if (#atomic_rmw(word, .or_, mask, .acquire) & mask != 0) {
            lockhooks.post_lock(word, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(word, lockhooks.try_lock);
        return Guard{ .word = word };
    }

    pub fn lock_timeout(word: *T, d: time.Duration) ?Guard {
        lockhooks.pre_lock(word, lockhooks.try_lock);
        if (!lock_word(word, deadline_after(d))) {
            lockhooks.post_lock(word, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(word, lockhooks.try_lock);
        return Guard{ .word = word };
    }

    fn lock_word(word: *T, deadline: ?time.Instant) bool {
        var spins: u32 = 0;
        while (true) {
            const s = #atomic_load(word, .relaxed);
            if (s & mask == 0) {
                if (#atomic_cmpxchg_weak(word, s, s | mask, .acquire, .relaxed) == null) return true;
                continue;
            }
            if (spins < 64) {
                spins += 1;
                #spin_hint();
                continue;
            }
            if (!park(T, word, s, deadline)) return false;
        }
    }
};

// ---------------------------------------------------------------- QueueLock

//*
MCS 队列锁（8 字节）：很多核一起抢同一把锁时用。每个等待者在自己的节点上转（不抢同一条缓存行）、转够了睡在自己的节点上，
先来先得。节点由调用方给，从拿锁到放锁都要在原地（后来的人把自己挂在它后面）：

    q.with_lock(|| => { update(); });

自己定的：std.md 原来写节点放在守卫里，但守卫按值返回就会挤动节点、后来的人可能已经写进了旧地址；让调用方给节点，看得见、挤不动
*//
pub const QueueLock = struct {
    tail: usize = 0, // 队尾的节点（0 是没人拿）

    pub const Node = struct {
        next: usize = 0,
        wait: u32 = 0, // 1：在转；2：睡了（交锁的人要叫）；0：轮到了
    };

    pub const Guard = struct {
        l: *QueueLock,
        n: *Node,

        pub fn deinit(self: *Guard) void {
            self.l.unlock(self.n);
        }
    };

    // 节点的地址在持锁期间保持不变。
    pub fn with_lock(self: *QueueLock, body: Fn() $R) R {
        var node = Node{};
        var guard = self.lock(&node);
        defer guard.deinit();
        return body();
    }

    pub fn lock(self: *QueueLock, n: *Node) Guard {
        lockhooks.pre_lock(self, 0);
        n.* = .{ .next = 0, .wait = 1 };
        const pred = #atomic_rmw(&self.tail, .xchg, #int_from_ptr(n), .acq_rel);
        if (pred != 0) {
            #atomic_store(&#ptr_from_int(*Node, pred).next, #int_from_ptr(n), .release);
            var spins: u32 = 0;
            while (#atomic_load(&n.wait, .acquire) != 0) {
                if (spins < 128) {
                    spins += 1;
                    #spin_hint();
                } else if (#atomic_cmpxchg(&n.wait, 1, 2, .acquire, .acquire) == null
                        or #atomic_load(&n.wait, .acquire) == 2) {
                    _ = futex_wait(&n.wait, 2, null);
                }
            }
        }
        lockhooks.post_lock(self, 0);
        return .{ .l = self, .n };
    }

    // 没人拿着、也没人排队时才拿到
    pub fn try_lock(self: *QueueLock, n: *Node) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        n.* = .{};
        if (#atomic_cmpxchg(&self.tail, 0, #int_from_ptr(n), .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        return Guard{ .l = self, .n };
    }

    // 放锁（一般经守卫的 deinit）：交给排在后面的；没人排就清掉队尾
    pub fn unlock(self: *QueueLock, n: *Node) void {
        lockhooks.pre_unlock(self, 0);
        self.handoff(n);
        lockhooks.post_unlock(self, 0);
    }

    fn handoff(self: *QueueLock, n: *Node) void {
        var next = #atomic_load(&n.next, .acquire);
        if (next == 0) {
            if (#atomic_cmpxchg(&self.tail, #int_from_ptr(n), 0, .release, .relaxed) == null) return;
            var backoff: u32 = 1;
            while (true) { // 有人刚换上队尾、还没挂到我后面：等它挂好（它在那两条指令中间被换下去时让出 CPU，同 SpinLock）
                next = #atomic_load(&n.next, .acquire);
                if (next != 0) break;
                for _ in [0..backoff) { #spin_hint(); }
                if (backoff < 1024) backoff *= 2 else sys.yield_cpu();
            }
        }
        const succ = #ptr_from_int(*Node, next);
        if (#atomic_rmw(&succ.wait, .xchg, 0, .release) == 2) futex_wake(&succ.wait, false);
    }
};

// ---------------------------------------------------------------- RwLock

const writer: u32 = 0x80000000; // state 的最高位：写者拿着；低位：读者的个数

// 读写锁的两种偏向（同一份实现）：prefer_writers 时有写者在等，新来的读者先等（写者不会被源源不断的读者饿死）；
// 不然只要没有写者拿着，读者就进（读要尽快、写很少且能等时用）
pub const RwLock = RwLockOf(true);
pub const ReaderRwLock = RwLockOf(false);

pub const RwLockOf(prefer_writers: bool) = struct {
    const Lock = Self; // 守卫里的 Self 是守卫自己

    state: u32 = 0,
    writers_waiting: u32 = 0,
    readers_parked: u32 = 0, // 因为有写者在等而睡在 writers_waiting 上的读者：不是 0 时放写锁才多叫醒一次
    owner: Owner = #zero(Owner), // debug 档：拿着写锁的线程

    pub const ReadGuard = struct {
        l: *Lock,

        pub fn deinit(self: *ReadGuard) void {
            self.l.unlock_read();
        }
    };

    pub const WriteGuard = struct {
        l: *Lock,

        pub fn deinit(self: *WriteGuard) void {
            self.l.unlock_write();
        }
    };

    /// 拿读锁（几个读的能同时拿着）：var g = l.read(); defer g.deinit();
    @also_called("lock_shared", "read_lock", "rlock", "lock_read", "shared_lock", "acquire_read")
    pub fn read(self: *Self) ReadGuard {
        self.read_raw();
        return .{ .l = self };
    }

    // 拿读锁、不要守卫：自己和 unlock_read 配对（C 的钩子用；一般用 read）
    pub fn read_raw(self: *Self) void {
        lockhooks.pre_lock(self, lockhooks.read);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & writer != 0) {
                _ = futex_wait(&self.state, s, null);
                continue;
            }
            const waiting = if (prefer_writers) #atomic_load(&self.writers_waiting, .seq_cst) else 0;
            if (waiting == 0) {
                if (#atomic_cmpxchg_weak(&self.state, s, s + 1, .acquire, .relaxed) == null) break;
                continue;
            }
            // 让在等的写者先：睡在 writers_waiting 上，不是 state 上——state 这时没有写者的位，那个写者拿到、写完、放掉以后
            // 它又是原来的值（丢了那次叫醒就一直睡，别的线程都走完了没人再叫）。writers_waiting 还是这个数时至少有一个写者
            // 还没拿到锁，它放锁时看得到 readers_parked、会来叫（两边都用 seq_cst：先记下要睡再比，先减完再看有没有人睡）
            _ = #atomic_rmw(&self.readers_parked, .add, 1, .seq_cst);
            _ = futex_wait(&self.writers_waiting, waiting, null);
            _ = #atomic_rmw(&self.readers_parked, .sub, 1, .seq_cst);
        }
        note_read(1);
        lockhooks.post_lock(self, lockhooks.read);
    }

    /// 放读锁（一般经 ReadGuard 的 deinit）
    @also_called("unlock_shared", "runlock", "read_unlock", "release_read")
    pub fn unlock_read(self: *Self) void {
        note_read(-1);
        lockhooks.pre_unlock(self, lockhooks.read);
        const left = #atomic_rmw(&self.state, .sub, 1, .release) - 1;
        if (left == 0) futex_wake(&self.state, true); // 最后一个读者走了：叫醒等着的写者
        lockhooks.post_unlock(self, lockhooks.read);
    }

    @also_called("try_lock_shared", "try_rlock")
    pub fn try_read(self: *Self) ?ReadGuard {
        lockhooks.pre_lock(self, lockhooks.read | lockhooks.try_lock);
        const s = #atomic_load(&self.state, .relaxed);
        if (s & writer != 0
                or (prefer_writers and #atomic_load(&self.writers_waiting, .relaxed) != 0)
                or #atomic_cmpxchg(&self.state, s, s + 1, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.read | lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        note_read(1);
        lockhooks.post_lock(self, lockhooks.read | lockhooks.try_lock);
        return ReadGuard{ .l = self };
    }

    /// 拿写锁（别的读的、写的都得等）：var g = l.write(); defer g.deinit();
    @also_called("lock", "write_lock", "lock_write", "lock_exclusive", "acquire_write")
    pub fn write(self: *Self) WriteGuard {
        self.write_raw();
        return .{ .l = self };
    }

    // 拿写锁、不要守卫：自己和 unlock_write 配对（C 的钩子用；一般用 write）
    pub fn write_raw(self: *Self) void {
        check_not_mine(
            &self.owner, "RwLock.write: this thread already holds the write lock (locking it again would wait forever)"
        );
        lockhooks.pre_lock(self, 0);
        _ = #atomic_rmw(&self.writers_waiting, .add, 1, .seq_cst);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s == 0 and #atomic_cmpxchg_weak(&self.state, 0, writer, .acquire, .relaxed) == null) break;
            if (s != 0) _ = futex_wait(&self.state, s, null);
        }
        _ = #atomic_rmw(&self.writers_waiting, .sub, 1, .seq_cst);
        lockhooks.post_lock(self, 0);
        set_owner(&self.owner);
    }

    /// 放写锁（一般经 WriteGuard 的 deinit）
    @also_called("unlock", "write_unlock", "release_write")
    pub fn unlock_write(self: *Self) void {
        release_owner(&self.owner, "RwLock.unlock_write: this thread doesn't hold the write lock");
        lockhooks.pre_unlock(self, 0);
        #atomic_store(&self.state, 0, .release);
        futex_wake(&self.state, true);
        // 给写者让路而睡着的读者（read_raw）：它们等的不是 state
        if (prefer_writers and #atomic_load(&self.readers_parked, .seq_cst) != 0)
            futex_wake(&self.writers_waiting, true);
        lockhooks.post_unlock(self, 0);
    }

    @also_called("try_lock")
    pub fn try_write(self: *Self) ?WriteGuard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        if (#atomic_cmpxchg(&self.state, 0, writer, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        set_owner(&self.owner);
        return WriteGuard{ .l = self };
    }
};

// ---------------------------------------------------------------- FairRwLock

// 公平的读写锁：取号排队、先来先得（连着的读者一起进）；读写都不会饿死、等的时间可预期。叫号时叫醒全部在等的（再各自查是不是自己）
pub const FairRwLock = struct {
    next: u32 = 0, // 下一个号
    serving: u32 = 0, // 叫到的号
    readers: u32 = 0, // 在里面的读者
    owner: Owner = #zero(Owner), // debug 档：拿着写锁的线程

    pub const ReadGuard = struct {
        l: *FairRwLock,

        pub fn deinit(self: *ReadGuard) void {
            self.l.unlock_read();
        }
    };

    pub const WriteGuard = struct {
        l: *FairRwLock,

        pub fn deinit(self: *WriteGuard) void {
            self.l.unlock_write();
        }
    };

    // 等叫到 my 号
    fn wait_turn(self: *FairRwLock, my: u32) void {
        while (true) {
            const s = #atomic_load(&self.serving, .acquire);
            if (s == my) return;
            _ = futex_wait(&self.serving, s, null);
        }
    }

    fn call_next(self: *FairRwLock) void {
        _ = #atomic_rmw(&self.serving, .add, 1, .release);
        futex_wake(&self.serving, true);
    }

    pub fn read(self: *FairRwLock) ReadGuard {
        lockhooks.pre_lock(self, lockhooks.read);
        self.wait_turn(#atomic_rmw(&self.next, .add, 1, .relaxed));
        _ = #atomic_rmw(&self.readers, .add, 1, .acquire); // 先进去、再叫下一个：排在后面的写者看得见
        self.call_next();
        lockhooks.post_lock(self, lockhooks.read);
        return .{ .l = self };
    }

    pub fn unlock_read(self: *FairRwLock) void {
        lockhooks.pre_unlock(self, lockhooks.read);
        if (#atomic_rmw(&self.readers, .sub, 1, .release) == 1) futex_wake(&self.readers, true); // 最后一个读者：叫醒等着的写者
        lockhooks.post_unlock(self, lockhooks.read);
    }

    // 没人排队时才拿到
    pub fn try_read(self: *FairRwLock) ?ReadGuard {
        lockhooks.pre_lock(self, lockhooks.read | lockhooks.try_lock);
        const s = #atomic_load(&self.serving, .relaxed);
        if (#atomic_cmpxchg(&self.next, s, s +% 1, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.read | lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        _ = #atomic_rmw(&self.readers, .add, 1, .acquire);
        self.call_next();
        lockhooks.post_lock(self, lockhooks.read | lockhooks.try_lock);
        return ReadGuard{ .l = self };
    }

    pub fn write(self: *FairRwLock) WriteGuard {
        check_not_mine(
            &self.owner,
            "FairRwLock.write: this thread already holds the write lock (locking it again would wait forever)"
        );
        lockhooks.pre_lock(self, 0);
        self.wait_turn(#atomic_rmw(&self.next, .add, 1, .relaxed));
        while (true) { // 轮到了：等前面进去的读者都出来（号不往下叫，后来的都等着）
            const r = #atomic_load(&self.readers, .acquire);
            if (r == 0) break;
            _ = futex_wait(&self.readers, r, null);
        }
        lockhooks.post_lock(self, 0);
        set_owner(&self.owner);
        return .{ .l = self };
    }

    pub fn unlock_write(self: *FairRwLock) void {
        release_owner(&self.owner, "FairRwLock.unlock_write: this thread doesn't hold the write lock");
        lockhooks.pre_unlock(self, 0);
        self.call_next();
        lockhooks.post_unlock(self, 0);
    }

    // 没人排队、里面也没读者时才拿到
    pub fn try_write(self: *FairRwLock) ?WriteGuard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        const s = #atomic_load(&self.serving, .relaxed);
        if (#atomic_load(&self.readers, .acquire) != 0
                or #atomic_cmpxchg(&self.next, s, s +% 1, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        set_owner(&self.owner);
        return WriteGuard{ .l = self };
    }
};

// ---------------------------------------------------------------- UpgradableRwLock

const up_writer: u32 = 0x80000000; // 写者占着（读者还没走完时也算：新来的读者先等）
const up_upgradable: u32 = 0x40000000; // 有一个能升级的读者
const up_readers: u32 = 0x3FFFFFFF; // 读者的个数

//*
能升级的读写锁：先读着看、要改时升级成写锁（查缓存、没有再填）。同一时间只有一个能升级的读者（两个都想升级就死锁了），
它和普通的读者一起读、挡住写者；升级时先挡住新来的读者，等里面的读者走完。写锁的守卫放掉以后降回能升级的读锁。

    var u = table.read_upgradable();
    if (lookup(id) == null) {
        var w = u.upgrade();
        fill(id);
        w.deinit();
    }
    u.deinit();
*//
pub const UpgradableRwLock = struct {
    state: u32 = 0,

    pub const ReadGuard = struct {
        l: *UpgradableRwLock,

        pub fn deinit(self: *ReadGuard) void {
            self.l.unlock_read();
        }
    };

    pub const WriteGuard = struct {
        l: *UpgradableRwLock,

        pub fn deinit(self: *WriteGuard) void {
            self.l.unlock_write();
        }
    };

    pub const UpgradableGuard = struct {
        l: *UpgradableRwLock,

        // 升级成写锁：等里面别的读者走完；守卫放掉以后又是能升级的读锁
        pub fn upgrade(self: *UpgradableGuard) WriteGuard {
            const l = self.l;
            lockhooks.pre_lock(l, 0);
            _ = #atomic_rmw(&l.state, .or_, up_writer, .acquire);
            l.wait_readers_gone();
            lockhooks.post_lock(l, 0);
            return .{ .l };
        }

        pub fn deinit(self: *UpgradableGuard) void {
            lockhooks.pre_unlock(self.l, lockhooks.read);
            _ = #atomic_rmw(&self.l.state, .and_, ~up_upgradable, .release);
            futex_wake(&self.l.state, true);
            lockhooks.post_unlock(self.l, lockhooks.read);
        }
    };

    fn wait_readers_gone(self: *UpgradableRwLock) void {
        while (true) {
            const s = #atomic_load(&self.state, .acquire);
            if (s & up_readers == 0) return;
            _ = futex_wait(&self.state, s, null);
        }
    }

    pub fn read(self: *UpgradableRwLock) ReadGuard {
        lockhooks.pre_lock(self, lockhooks.read);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & up_writer == 0) {
                if (#atomic_cmpxchg_weak(&self.state, s, s + 1, .acquire, .relaxed) == null) break;
                continue;
            }
            _ = futex_wait(&self.state, s, null);
        }
        lockhooks.post_lock(self, lockhooks.read);
        return .{ .l = self };
    }

    pub fn unlock_read(self: *UpgradableRwLock) void {
        lockhooks.pre_unlock(self, lockhooks.read);
        if ((#atomic_rmw(&self.state, .sub, 1, .release) - 1) & up_readers == 0) futex_wake(&self.state, true);
        lockhooks.post_unlock(self, lockhooks.read);
    }

    pub fn read_upgradable(self: *UpgradableRwLock) UpgradableGuard {
        lockhooks.pre_lock(self, lockhooks.read);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & (up_writer | up_upgradable) == 0) {
                if (#atomic_cmpxchg_weak(&self.state, s, s | up_upgradable, .acquire, .relaxed) == null) break;
                continue;
            }
            _ = futex_wait(&self.state, s, null);
        }
        lockhooks.post_lock(self, lockhooks.read);
        return .{ .l = self };
    }

    pub fn write(self: *UpgradableRwLock) WriteGuard {
        lockhooks.pre_lock(self, 0);
        while (true) { // 先占住写者的位（挡住新来的读者），再等里面的读者走完
            const s = #atomic_load(&self.state, .relaxed);
            if (s & (up_writer | up_upgradable) == 0) {
                if (#atomic_cmpxchg_weak(&self.state, s, s | up_writer, .acquire, .relaxed) == null) break;
                continue;
            }
            _ = futex_wait(&self.state, s, null);
        }
        self.wait_readers_gone();
        lockhooks.post_lock(self, 0);
        return .{ .l = self };
    }

    // 放写锁：升级来的降回能升级的读锁，直接拿的就放了
    pub fn unlock_write(self: *UpgradableRwLock) void {
        lockhooks.pre_unlock(self, 0);
        _ = #atomic_rmw(&self.state, .and_, ~up_writer, .release);
        futex_wake(&self.state, true);
        lockhooks.post_unlock(self, 0);
    }

    pub fn try_read(self: *UpgradableRwLock) ?ReadGuard {
        const s = #atomic_load(&self.state, .relaxed);
        if (s & up_writer != 0 or #atomic_cmpxchg(&self.state, s, s + 1, .acquire, .relaxed) != null) return null;
        lockhooks.post_lock(self, lockhooks.read | lockhooks.try_lock);
        return ReadGuard{ .l = self };
    }

    pub fn try_write(self: *UpgradableRwLock) ?WriteGuard {
        if (#atomic_cmpxchg(&self.state, 0, up_writer, .acquire, .relaxed) != null) return null;
        lockhooks.post_lock(self, lockhooks.try_lock);
        return WriteGuard{ .l = self };
    }
};

// ---------------------------------------------------------------- ShardedRwLock

const shard_count: usize = 16;
var shard_next: u32 = 0;
threadlocal var my_shard: u32 = 0xFFFFFFFF;

// 这个线程用的那一片（第一次用时轮着分：线程挪到别的核上也还是这片，守卫里记着拿的是哪片）
fn shard_index() usize {
    if (my_shard == 0xFFFFFFFF) my_shard = #atomic_rmw(&shard_next, .add, 1, .relaxed) % (shard_count as u32);
    return my_shard as usize;
}

// 分片的读写锁：读非常多、从很多线程读（全局配置、注册表）。读者只锁自己那片（不抢同一条缓存行），写者按顺序锁全部（写很贵）
pub const ShardedRwLock = struct {
    shards: [16]CachePadded(RwLock) = #zero([16]CachePadded(RwLock)),

    pub const ReadGuard = struct {
        shard: *RwLock,

        pub fn deinit(self: *ReadGuard) void {
            self.shard.unlock_read();
        }
    };

    pub const WriteGuard = struct {
        l: *ShardedRwLock,

        pub fn deinit(self: *WriteGuard) void {
            var i = shard_count;
            while (i > 0) {
                i -= 1;
                self.l.shards[i].value.unlock_write();
            }
        }
    };

    pub fn read(self: *ShardedRwLock) ReadGuard {
        const sh = &self.shards[shard_index()].value;
        sh.read_raw();
        return .{ .shard = sh };
    }

    pub fn try_read(self: *ShardedRwLock) ?ReadGuard {
        const sh = &self.shards[shard_index()].value;
        if (sh.try_read()) |_| return ReadGuard{ .shard = sh }; // 拿到了的归这个守卫放
        return null;
    }

    pub fn write(self: *ShardedRwLock) WriteGuard {
        for *sh in &self.shards { sh.value.write_raw(); }
        return .{ .l = self };
    }
};

// ---------------------------------------------------------------- SeqLock

//*
顺序锁：小数据、读极多写极少，读者完全不挡写者（读到一半被改了就重读）。写者之间靠里面的一把 SpinLock 互斥。
T 要能按位拷（没有指针指着自己的那种）、对齐不超过 8；按字用原子操作拷，读者和写者同时碰也不算数据竞争。

    var cam: sync.SeqLock(Camera) = .{};
    const c = cam.load();
    cam.store(new_cam);
*//
pub const SeqLock(T: type) = struct {
    // 按字存（32 位上一个字 4 字节）；T 按 8 对齐而字是 4 字节的（armv7、32 位 Windows 上带 i64 / f64 的）按 8 字节的字存：
    // 64 位的原子读写 32 位的 ARM（ldrexd / strexd）、i386（cmpxchg8b）都有
    const Word = if (#align_of(T) > #size_of(usize)) u64 else usize;
    const n = (#size_of(T) + #size_of(Word) - 1) / #size_of(Word);

    seq: u32 = 0, // 单数：写者正在改
    lock: SpinLock = .{},
    words: [n]Word = #zero([n]Word),

    pub fn init(v: T) Self {
        var s: Self = .{};
        s.store(v);
        return s;
    }

    pub fn load(self: *const Self) T {
        if (#align_of(T) > #align_of(Word)) #compile_error("SeqLock: T's alignment is over 8 bytes");
        var backoff: u32 = 1;
        while (true) {
            const v1 = #atomic_load(&self.seq, .acquire);
            if (v1 & 1 != 0) { // 写者正在改：退避，转够了让出 CPU（写者被换下去时别一直空转，同 SpinLock）
                for _ in [0..backoff) { #spin_hint(); }
                if (backoff < 1024) backoff *= 2 else sys.yield_cpu();
                continue;
            }
            var buf: [n]Word = undefined;
            for i in [0..n) { buf[i] = #atomic_load(&self.words[i], .relaxed); }
            #fence(.acquire);
            if (#atomic_load(&self.seq, .relaxed) == v1) return (&buf as *T).*;
        }
    }

    pub fn store(self: *Self, v: T) void {
        self.lock.with_lock(|| => {
            var buf: [n]Word = #zero([n]Word);
            (&buf as *T).* = v;
            const s = #atomic_load(&self.seq, .relaxed);
            #atomic_store(&self.seq, s + 1, .relaxed);
            #fence(.release);
            for i in [0..n) { #atomic_store(&self.words[i], buf[i], .relaxed); }
            #atomic_store(&self.seq, s + 2, .release);
        });
    }
};

// ---------------------------------------------------------------- Snapshot（QSBR）

//*
读不加锁的大块数据（资源表、关卡数据），写的时候整份换（RCU 的 QSBR 做法）：
- 读者线程先 sync.register_reader()（退出前 unregister_reader()）；load() 给只读的指针，到这个线程下一次 sync.quiescent() 之前都有效；
  引擎每帧调一次 quiescent()（静止点：这时手上没有拿着任何 Snapshot 给的指针）
- 写者 publish(a, 新值)：换上新版本，旧的记下换掉时的纪元；所有登记了的线程都报过之后的静止点，旧的才放
- 旧版本攒到 8 个还放不掉（有登记了的线程一直不报）：debug 档打一次警告
没登记的线程 load 是错的（它的指针随时可能被放掉）：debug 档 panic。
*//

// 一个登记了的读者线程：最近一次报静止点时的全局纪元
const QsbrReader = struct {
    @align(8) epoch: u64 = 0, // 0：没登记（原子地读写：8 对齐，i386 上 u64 只按 4）
    next: usize = 0, // 登记表里的下一个
};

@align(8) var qsbr_epoch: u64 = 1;
var qsbr_lock: Mutex = .{};
var qsbr_readers: usize = 0; // 登记表（单链表，拿着 qsbr_lock 改）
threadlocal var qsbr_me: QsbrReader = .{};

// 这个线程要读 Snapshot 了：登记（重复登记没事）
pub fn register_reader() void {
    qsbr_lock.with_lock(|| => {
        if (qsbr_me.epoch != 0) return;
        #atomic_store(&qsbr_me.epoch, #atomic_load(&qsbr_epoch, .seq_cst), .seq_cst);
        qsbr_me.next = qsbr_readers;
        qsbr_readers = #int_from_ptr(&qsbr_me);
    });
}

// 不再读了（线程退出前一定要调：表里留着它的记录会一直挡着放旧版本，记录本身也随线程没了）
pub fn unregister_reader() void {
    qsbr_lock.with_lock(|| => {
        if (qsbr_me.epoch == 0) return;
        const me_addr = #int_from_ptr(&qsbr_me);
        if (qsbr_readers == me_addr) {
            qsbr_readers = qsbr_me.next;
        } else {
            var r = qsbr_readers;
            while (r != 0) {
                const rec = #ptr_from_int(*QsbrReader, r);
                if (rec.next == me_addr) {
                    rec.next = qsbr_me.next;
                    break;
                }
                r = rec.next;
            }
        }
        #atomic_store(&qsbr_me.epoch, 0, .seq_cst);
        qsbr_me.next = 0;
    });
}

// 静止点：这个线程现在没拿着任何 Snapshot 给的指针（之前 load 的都不再用）
pub fn quiescent() void {
    if (qsbr_me.epoch == 0) return;
    #atomic_store(&qsbr_me.epoch, #atomic_load(&qsbr_epoch, .seq_cst), .seq_cst);
}

// 所有登记了的线程报过的最小纪元（没人登记时谁也不挡：给最大值）
fn qsbr_min() u64 {
    var m: u64 = 0xFFFFFFFFFFFFFFFF;
    qsbr_lock.with_lock(|| => {
        var r = qsbr_readers;
        while (r != 0) {
            const rec = #ptr_from_int(*QsbrReader, r);
            const e = #atomic_load(&rec.epoch, .seq_cst);
            if (e < m) m = e;
            r = rec.next;
        }
    });
    return m;
}

pub const Snapshot(T: type) = struct {
    const Version = struct {
        value: T,
        a: mem.Allocator,
        retired_at: u64 = 0, // 换掉时的纪元：所有线程都报过不小于它的静止点才放
        next: usize = 0, // 待放的链表里的下一个
    };

    current: usize = 0, // *Version；0 是还没发布过
    lock: Mutex = .{}, // 写者之间、待放的链表
    retired: usize = 0, // 换下来、还不能放的版本
    pending: u32 = 0,
    warned: bool = false,

    // 当前的版本；还没发布过是 null。指针到这个线程下一次 sync.quiescent() 之前有效
    pub fn load(self: *const Self) ?*const T {
        if (builtin.mode == .debug and #atomic_load(&qsbr_me.epoch, .relaxed) == 0)
            #panic("Snapshot.load: this thread isn't registered (call sync.register_reader() first)");
        const v = #atomic_load(&self.current, .acquire);
        if (v == 0) return null;
        return &#ptr_from_int(*Version, v).value;
    }

    // 换上新版本（v 拷进新分配的一份）；顺手放掉已经没人用的旧版本
    pub fn publish(self: *Self, a: mem.Allocator, v: T) !void {
        const ver = mem.create(a, Version);
        ver.* = .{ .value = v, .a = a };
        self.lock.with_lock(|| => {
            const old = #atomic_rmw(&self.current, .xchg, #int_from_ptr(ver), .seq_cst);
            if (old != 0) {
                const o = #ptr_from_int(*Version, old);
                o.retired_at = #atomic_rmw(&qsbr_epoch, .add, 1, .seq_cst) + 1; // 换了以后的纪元
                o.next = self.retired;
                self.retired = old;
                self.pending += 1;
            }
            self.collect_locked();
        });
    }

    // 放掉已经没人用的旧版本（publish 会顺手做；长时间不发布时可以自己调）
    pub fn collect(self: *Self) void {
        self.lock.with_lock(|| => self.collect_locked());
    }

    // 还没放的旧版本有几个
    pub fn pending_count(self: *Self) u32 {
        var count: u32 = 0;
        self.lock.with_lock(|| => { count = self.pending; });
        return count;
    }

    fn collect_locked(self: *Self) void {
        if (self.retired == 0) return;
        const m = qsbr_min();
        var keep: usize = 0;
        var r = self.retired;
        while (r != 0) {
            const ver = #ptr_from_int(*Version, r);
            const next = ver.next;
            if (ver.retired_at <= m) {
                mem.destroy(ver.a, ver);
                self.pending -= 1;
            } else {
                ver.next = keep;
                keep = r;
            }
            r = next;
        }
        self.retired = keep;
        if (builtin.mode == .debug and self.pending >= 8 and !self.warned) {
            self.warned = true;
            sys.warn($"sync.Snapshot: {self.pending} old versions can't be freed: a registered reader thread isn't calling sync.quiescent()");
        }
    }

    // 放掉全部（当前的和旧的）；要在没人再读的时候调
    pub fn deinit(self: *Self) void {
        var r = self.retired;
        while (r != 0) {
            const ver = #ptr_from_int(*Version, r);
            r = ver.next;
            mem.destroy(ver.a, ver);
        }
        self.retired = 0;
        self.pending = 0;
        if (self.current != 0) {
            const cur = #ptr_from_int(*Version, self.current);
            mem.destroy(cur.a, cur);
            self.current = 0;
        }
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
        const began = time.Instant.now();
        while (#atomic_load(&self.seq, .relaxed) == s) { // 没人叫却醒了的（Windows 会）接着等满
            var left: ?u64 = null;
            if (ns) |n| {
                const spent = began.elapsed().ns;
                if (spent >= n) break;
                left = n - spent;
            }
            _ = futex_wait(&self.seq, s, left);
        }
        m.lock_raw();
        return #atomic_load(&self.seq, .relaxed) != s;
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

// 计数信号量：最多 N 个同时进（permits 是起始的个数）
pub const Semaphore = struct {
    permits: u32 = 0, // 还能进来几个（同 io.Semaphore）

    pub fn acquire(self: *Semaphore) void {
        while (true) {
            const c = #atomic_load(&self.permits, .relaxed);
            if (c > 0) {
                if (#atomic_cmpxchg_weak(&self.permits, c, c - 1, .acquire, .relaxed) == null) return;
                continue;
            }
            _ = futex_wait(&self.permits, 0, null);
        }
    }

    pub fn try_acquire(self: *Semaphore) bool {
        const c = #atomic_load(&self.permits, .relaxed);
        return c > 0 and #atomic_cmpxchg(&self.permits, c, c - 1, .acquire, .relaxed) == null;
    }

    pub fn release(self: *Semaphore, n: u32 = 1) void {
        _ = #atomic_rmw(&self.permits, .add, n, .release);
        futex_wake(&self.permits, n > 1);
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

// 可重复用的屏障：parties 个线程都到了再一起走；wait 返回这是第几轮。线程可以比 parties 多（多出来的进下一轮）。
// “这是第几轮”和“到了几个”要一起看、一起改，所以在一把锁里（同 Rust 的 Barrier；分开的两个原子变量时，晚到一步的线程
// 会拿着上一轮的轮次号把自己算进下一轮、不等就过去，那一轮剩下的线程永远等不齐）
pub const Barrier = struct {
    parties: u32,
    m: Mutex = .{},
    c: Condition = .{},
    arrived: u32 = 0, // 这一轮到了几个（m 守着）
    round: u32 = 0,

    pub fn wait(self: *Barrier) u32 {
        var g = self.m.lock();
        defer g.deinit();
        const r = self.round;
        self.arrived += 1;
        if (self.arrived == self.parties) { // 最后一个到的开下一轮、叫醒全部
            self.arrived = 0;
            self.round = self.round +% 1;
            self.c.broadcast();
            return r;
        }
        while (self.round == r) self.c.wait(&g);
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

// 第一次用时才算的值：几个线程同时第一次 get 时只有一个跑 make，别的等它算完（make 里 panic 就结束进程，不留半初始化的值）
//     var cfg: sync.Lazy(Config) = .{ .make = load_config };
//     const c = cfg.get();
pub const Lazy(T: type) = struct {
    make: *fn () T,
    state: u32 = once_new,
    value: T = undefined,

    pub fn get(self: *Self) *T {
        if (#atomic_load(&self.state, .acquire) == once_done) return &self.value;
        if (#atomic_cmpxchg(&self.state, once_new, once_running, .acquire, .acquire) == null) {
            self.value = self.make();
            #atomic_store(&self.state, once_done, .release);
            futex_wake(&self.state, true);
            return &self.value;
        }
        while (true) {
            const st = #atomic_load(&self.state, .acquire);
            if (st == once_done) return &self.value;
            _ = futex_wait(&self.state, st, null);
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

    // 只把数据指针交给回调，守卫留在这里；回调的返回值带出来（别把那个指针带出来：锁已经放了）。
    pub fn with_lock(self: *Self, body: Fn(*T) $R) R {
        var guard = self.lock();
        defer guard.deinit();
        return body(guard.value);
    }

    pub fn lock(self: *Self) Guard {
        return .{ .value = &self.value, .inner = self.l.lock() };
    }
};

// 带数据的读写锁：read() 给只读的 g.value，write() 给能改的；锁的种类是第二个参数（默认 RwLock，也可以 FairRwLock 这些）
pub const RwLocked(T: type, L: type = RwLock) = struct {
    value: T,
    l: L = .{},

    pub const ReadGuard = struct {
        value: *const T,
        inner: L.ReadGuard,

        pub fn deinit(self: *ReadGuard) void {
            self.inner.deinit();
        }
    };

    pub const WriteGuard = struct {
        value: *T,
        inner: L.WriteGuard,

        pub fn deinit(self: *WriteGuard) void {
            self.inner.deinit();
        }
    };

    pub fn with_read(self: *Self, body: Fn(*const T) $R) R {
        var guard = self.read();
        defer guard.deinit();
        return body(guard.value);
    }

    pub fn with_write(self: *Self, body: Fn(*T) $R) R {
        var guard = self.write();
        defer guard.deinit();
        return body(guard.value);
    }

    pub fn read(self: *Self) ReadGuard {
        return .{ .value = &self.value, .inner = self.l.read() };
    }

    pub fn write(self: *Self) WriteGuard {
        return .{ .value = &self.value, .inner = self.l.write() };
    }
};

// Windows（WaitOnAddress 在 synchronization 库里，链接时带上）

// Linux
