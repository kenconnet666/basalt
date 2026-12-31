//*
协程用的锁和队列（std.md 第 3.3 节）：Mutex、RwLock、Condition、Semaphore、Event、Barrier、Queue(T)。和 std.core.sync 同名同用法，只是等的时候经 Io 的 futex 等：
阻塞版睡线程（这时就是普通的线程锁）、事件版让出协程（不卡住事件循环）。全 0 就是初始状态（= .{}），Queue 要 init 一块缓冲。

    var m: io.Mutex = .{};
    {
        var g = m.lock(fs);                   // 等的时候让出协程
        // 用完后调用 g.deinit()，提前返回也要释放。
        shared.count += 1;
    }
    var q = try io.Queue(Job).init(a, 64);     // 有界：满了 put 等，空了 get 等
    // 用完后调用 q.deinit(a)，提前返回也要释放。
    try q.put(fs, job);                         // 关了是 error.closed
    while (q.get(fs)) |j| run(j);               // 关了、取完是 null

边界（自己定的）：等锁不响应取消（别人马上就放）；会一直等下去的——事件、条件变量、信号量、屏障、队列，带不带时限（wait_timeout、get_timeout）响应；Mutex 不自旋（事件版只有一个线程在跑协程，
自旋等不来别人放锁）；不记持有者（自己锁自己是死锁，事件版会报“所有协程都在等”）。
Mutex、RwLock 调锁的钩子（std.core.diag.lockhooks：--sanitize=thread 时 TSan 认得、--profile 时报给 Tracy）；Condition、Barrier、Queue 经 Mutex。
*//

import std.core.mem;
import std.core.time;
import std.thread.lockhooks;
import ..fs.{Io};

const unlocked: u32 = 0;
const locked: u32 = 1;
const contended: u32 = 2; // 拿着、还有人在等（放的时候要叫醒）

// 互斥锁（4 字节）
pub const Mutex = struct {
    state: u32 = unlocked,

    pub const Guard = struct {
        m: *Mutex,
        io: Io,

        pub fn deinit(self: *Guard) void {
            self.m.unlock(self.io);
        }
    };

    @also_called("acquire", "enter")
    pub fn lock(self: *Mutex, io: Io) Guard {
        lockhooks.pre_lock(self, 0);
        if (#atomic_cmpxchg(&self.state, unlocked, locked, .acquire, .relaxed) != null) {
            while (#atomic_rmw(&self.state, .xchg, contended, .acquire) != unlocked)
                io.futex_wait(&self.state, contended);
        }
        lockhooks.post_lock(self, 0);
        return .{ .m = self, .io };
    }

    pub fn try_lock(self: *Mutex, io: Io) ?Guard {
        lockhooks.pre_lock(self, lockhooks.try_lock);
        if (#atomic_cmpxchg(&self.state, unlocked, locked, .acquire, .relaxed) != null) {
            lockhooks.post_lock(self, lockhooks.try_lock | lockhooks.try_failed);
            return null;
        }
        lockhooks.post_lock(self, lockhooks.try_lock);
        return Guard{ .m = self, .io };
    }

    // 放锁（一般经守卫的 deinit）
    @also_called("release", "leave", "exit")
    pub fn unlock(self: *Mutex, io: Io) void {
        lockhooks.pre_unlock(self, 0);
        const was = #atomic_rmw(&self.state, .xchg, unlocked, .release);
        lockhooks.post_unlock(self, 0);
        if (was == contended) io.futex_wake(&self.state, false);
    }
};

// 计数信号量：最多 permits 个同时进（比如最多 8 个下载）
pub const Semaphore = struct {
    permits: u32 = 0,

    /// 进一个，满了等。所在的协程被取消了是 error.canceled（没进）
    @also_called("wait", "enter")
    pub fn acquire(self: *Semaphore, io: Io) !void {
        while (true) {
            const c = #atomic_load(&self.permits, .relaxed);
            if (c > 0) {
                if (#atomic_cmpxchg(&self.permits, c, c - 1, .acquire, .relaxed) == null) return;
                continue;
            }
            try io.futex_wait_or_cancel(&self.permits, 0);
        }
    }

    pub fn try_acquire(self: *Semaphore) bool {
        const c = #atomic_load(&self.permits, .relaxed);
        return c > 0 and #atomic_cmpxchg(&self.permits, c, c - 1, .acquire, .relaxed) == null;
    }

    pub fn release(self: *Semaphore, io: Io, n: u32 = 1) void {
        _ = #atomic_rmw(&self.permits, .add, n, .release);
        io.futex_wake(&self.permits, n > 1);
    }
};

// 信号：set 以后 wait 的都放行，直到 reset
pub const Event = struct {
    signaled: u32 = 0,

    pub fn set(self: *Event, io: Io) void {
        #atomic_store(&self.signaled, 1, .release);
        io.futex_wake(&self.signaled, true);
    }

    pub fn reset(self: *Event) void {
        #atomic_store(&self.signaled, 0, .relaxed);
    }

    pub fn is_set(self: *Event) bool {
        return #atomic_load(&self.signaled, .acquire) == 1;
    }

    /// 等到 set。所在的协程被取消了是 error.canceled（以前不醒：组一 deinit 就永远等它，服务关不掉）
    pub fn wait(self: *Event, io: Io) !void {
        while (!self.is_set()) try io.futex_wait_or_cancel(&self.signaled, 0);
    }

    /// 同 wait，取消了也等到底：收尾时要等的（别人手里还拿着这边栈上的东西）。多半要的是 wait
    @also_called("wait_always", "wait_forced", "waitUncancelable")
    pub fn wait_uncancelable(self: *Event, io: Io) void {
        while (!self.is_set()) io.futex_wait(&self.signaled, 0);
    }

    // 最多等 d：set 了给 true，到时间给 false。等的时候所在的协程被取消了是 error.canceled（到点做事、有事提前叫醒的循环：
    // while (true) { _ = try self.changed.wait_timeout(fs, until_next()); self.changed.reset(); … }）
    @also_called("wait_within", "wait_for", "timed_wait", "wait_until")
    pub fn wait_timeout(self: *Event, io: Io, d: time.Duration) !bool {
        const began = time.Instant.now();
        while (!self.is_set()) {
            const left = d.ns -| began.elapsed().ns;
            if (left == 0) return false;
            try io.futex_wait_within(&self.signaled, 0, .{ .ns = left }, true);
        }
        return true;
    }
};

// 读写锁（写优先：有人等着写时新来的读者排在后面）。state：低 30 位是读者数、第 30 位是有人在写、第 31 位是有写者在等
pub const RwLock = struct {
    state: u32 = 0,

    const writing: u32 = 1 << 30;
    const writer_waiting: u32 = 1 << 31;
    const readers: u32 = writing - 1;

    pub const ReadGuard = struct {
        l: *RwLock,
        io: Io,

        pub fn deinit(self: *ReadGuard) void {
            self.l.unlock_read(self.io);
        }
    };

    pub const WriteGuard = struct {
        l: *RwLock,
        io: Io,

        pub fn deinit(self: *WriteGuard) void {
            self.l.unlock_write(self.io);
        }
    };

    pub fn read(self: *RwLock, io: Io) ReadGuard {
        lockhooks.pre_lock(self, lockhooks.read);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & (writing | writer_waiting) == 0) {
                if (#atomic_cmpxchg(&self.state, s, s + 1, .acquire, .relaxed) == null) {
                    lockhooks.post_lock(self, lockhooks.read);
                    return .{ .l = self, .io };
                }
                continue;
            }
            io.futex_wait(&self.state, s);
        }
    }

    pub fn write(self: *RwLock, io: Io) WriteGuard {
        lockhooks.pre_lock(self, 0);
        while (true) {
            const s = #atomic_load(&self.state, .relaxed);
            if (s & (writing | readers) == 0) { // 没人在读、在写：拿到（顺手清掉“有写者在等”，还在等的会再标上）
                if (#atomic_cmpxchg(&self.state, s, writing, .acquire, .relaxed) == null) {
                    lockhooks.post_lock(self, 0);
                    return .{ .l = self, .io };
                }
                continue;
            }
            if (s & writer_waiting == 0
                    and #atomic_cmpxchg(&self.state, s, s | writer_waiting, .relaxed, .relaxed) != null)
                continue;
            io.futex_wait(&self.state, s | writer_waiting);
        }
    }

    fn unlock_read(self: *RwLock, io: Io) void {
        lockhooks.pre_unlock(self, lockhooks.read);
        const before = #atomic_rmw(&self.state, .sub, 1, .release);
        lockhooks.post_unlock(self, lockhooks.read);
        if (before & readers == 1 and before & writer_waiting != 0) io.futex_wake(&self.state, true); // 最后一个读者：叫等着的写者
    }

    fn unlock_write(self: *RwLock, io: Io) void {
        lockhooks.pre_unlock(self, 0);
        _ = #atomic_rmw(&self.state, .and_, ~writing, .release);
        lockhooks.post_unlock(self, 0);
        io.futex_wake(&self.state, true); // 读者、写者都叫起来重新抢
    }
};

// 条件变量：拿着 io.Mutex 的守卫 wait（放锁、等、再拿锁）；醒来要重新查条件（可能是别人先拿走了）：
//     while (q.len == 0) try more.wait(&held);
pub const Condition = struct {
    seq: u32 = 0,

    /// 所在的协程被取消了是 error.canceled，锁照样拿回来了
    pub fn wait(self: *Condition, g: *Mutex.Guard) !void {
        const seen = #atomic_load(&self.seq, .acquire);
        g.m.unlock(g.io);
        defer g.* = g.m.lock(g.io);
        while (#atomic_load(&self.seq, .acquire) == seen) try g.io.futex_wait_or_cancel(&self.seq, seen);
    }

    /// 同 wait，取消了也等到底（见 Event.wait_uncancelable）
    @also_called("wait_always", "wait_forced", "waitUncancelable")
    pub fn wait_uncancelable(self: *Condition, g: *Mutex.Guard) void {
        const seen = #atomic_load(&self.seq, .acquire);
        g.m.unlock(g.io);
        while (#atomic_load(&self.seq, .acquire) == seen) g.io.futex_wait(&self.seq, seen);
        g.* = g.m.lock(g.io);
    }

    // 最多等 d：到时间给 false，取消了是 error.canceled（锁都照样拿回来了）。醒来要重新查条件
    @also_called("wait_within", "wait_for", "timed_wait")
    pub fn wait_timeout(self: *Condition, g: *Mutex.Guard, d: time.Duration) !bool {
        const began = time.Instant.now();
        const seen = #atomic_load(&self.seq, .acquire);
        g.m.unlock(g.io);
        defer g.* = g.m.lock(g.io);
        // 没人叫却醒了（Windows 的 WaitOnAddress 会，系统的计时也会早一丁点）：接着等满，不说成是被叫醒的
        while (#atomic_load(&self.seq, .acquire) == seen) {
            const spent = began.elapsed();
            if (spent >= d) break;
            try g.io.futex_wait_within(&self.seq, seen, d - spent, true);
        }
        return #atomic_load(&self.seq, .acquire) != seen;
    }

    pub fn signal(self: *Condition, io: Io) void {
        _ = #atomic_rmw(&self.seq, .add, 1, .release);
        io.futex_wake(&self.seq, false);
    }

    pub fn broadcast(self: *Condition, io: Io) void {
        _ = #atomic_rmw(&self.seq, .add, 1, .release);
        io.futex_wake(&self.seq, true);
    }
};

// 屏障：凑齐 count 个一起放行，放行以后能接着用（下一轮）；返回第几个到的（0 是最后到的那个）。
// 等着被取消了是 error.canceled，那一个不算到过
pub const Barrier = struct {
    count: u32,
    arrived: u32 = 0,
    round: u32 = 0,
    m: Mutex = .{},

    pub fn wait(self: *Barrier, io: Io) !u32 {
        var g = self.m.lock(io);
        const round = self.round;
        self.arrived += 1;
        const left = self.count - self.arrived;
        if (left == 0) {
            self.arrived = 0;
            _ = #atomic_rmw(&self.round, .add, 1, .release);
            g.deinit();
            io.futex_wake(&self.round, true);
            return 0;
        }
        g.deinit();
        while (#atomic_load(&self.round, .acquire) == round) io.futex_wait_or_cancel(&self.round, round) catch |e| {
            var again = self.m.lock(io);
            defer again.deinit();
            if (self.round != round) break; // 正好放行了：算过了
            self.arrived -= 1;
            return e;
        };
        return left;
    }
};

/// 协程之间交东西的有界队列（同 Go 的 chan）：满了 put 等、空了 get 等；close 以后 put 是 error.closed，get 把剩下的取完再给 null。
/// 线程之间的是 thread.Channel——协程里用它会让整个循环停下来等
@also_called("Channel", "Chan", "channel", "BoundedQueue", "AsyncQueue", "mpsc")
pub const Queue(T: type) = struct {
    items: []T,
    head: usize = 0,
    len: usize = 0,
    closed: bool = false,
    m: Mutex = .{},
    // 两个序号当条件变量用：等的一方先记下序号、放锁、按序号等（中间有人加过就马上回来）
    not_empty: u32 = 0,
    not_full: u32 = 0,

    // 最多放 capacity 个（capacity > 0）
    pub fn init(a: mem.Allocator, capacity: usize) Self {
        if (capacity == 0) #panic("io.Queue.init: the capacity must be at least 1");
        return .{ .items = mem.alloc(a, T, capacity) };
    }

    // 还在里面的值不管（有要放的东西的话先取完）
    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.items);
    }

    // 放进去：满了等有空位；关了是 error.closed，等的时候所在的协程被取消了是 error.canceled
    @also_called("push", "send", "enqueue", "add", "offer")
    pub fn put(self: *Self, io: Io, x: T) !void {
        var g = self.m.lock(io);
        while (self.len == self.items.len and !self.closed) {
            const seq = #atomic_load(&self.not_full, .acquire);
            g.deinit();
            try io.futex_wait_or_cancel(&self.not_full, seq);
            g = self.m.lock(io);
        }
        if (self.closed) {
            g.deinit();
            return error.closed;
        }
        self.items[(self.head + self.len) % self.items.len] = x;
        self.len += 1;
        _ = #atomic_rmw(&self.not_empty, .add, 1, .release);
        g.deinit();
        io.futex_wake(&self.not_empty, false);
    }

    // 不等：满了或者关了返回 false
    @also_called("try_push", "try_send")
    pub fn try_put(self: *Self, io: Io, x: T) bool {
        var g = self.m.lock(io);
        if (self.len == self.items.len or self.closed) {
            g.deinit();
            return false;
        }
        self.items[(self.head + self.len) % self.items.len] = x;
        self.len += 1;
        _ = #atomic_rmw(&self.not_empty, .add, 1, .release);
        g.deinit();
        io.futex_wake(&self.not_empty, false);
        return true;
    }

    // 取一个：空了等；关了而且取完了是 null，等的时候所在的协程被取消了也是 null（while (q.get(fs)) |x| 两样都自己停）
    @also_called("pop", "recv", "receive", "take", "dequeue", "next", "poll")
    pub fn get(self: *Self, io: Io) ?T {
        var g = self.m.lock(io);
        while (self.len == 0 and !self.closed) {
            const seq = #atomic_load(&self.not_empty, .acquire);
            g.deinit();
            io.futex_wait_or_cancel(&self.not_empty, seq) catch return null;
            g = self.m.lock(io);
        }
        if (self.len == 0) {
            g.deinit();
            return null;
        }
        const x = self.take();
        g.deinit();
        io.futex_wake(&self.not_full, false);
        return x;
    }

    // 最多等 d：到时间还是空的是 error.timed_out；关了而且取完了是 null，所在的协程被取消了是 error.canceled
    @also_called("recv_timeout", "poll_timeout", "pop_timeout", "get_within")
    pub fn get_timeout(self: *Self, io: Io, d: time.Duration) !?T {
        const began = time.Instant.now();
        while (true) {
            const seq = #atomic_load(&self.not_empty, .acquire);
            if (self.try_get(io)) |x| return x;
            if (#atomic_load(&self.closed, .acquire)) return self.try_get(io); // 看完空的、关上以前又放进来的
            const left = d.ns -| began.elapsed().ns;
            if (left == 0) return error.timed_out;
            try io.futex_wait_within(&self.not_empty, seq, .{ .ns = left }, true);
        }
    }

    // 不等：空了返回 null
    pub fn try_get(self: *Self, io: Io) ?T {
        var g = self.m.lock(io);
        if (self.len == 0) {
            g.deinit();
            return null;
        }
        const x = self.take();
        g.deinit();
        io.futex_wake(&self.not_full, false);
        return x;
    }

    // 关上：等着 put 的拿到 error.closed，等着 get 的取完剩下的拿到 null
    pub fn close(self: *Self, io: Io) void {
        var g = self.m.lock(io);
        self.closed = true;
        _ = #atomic_rmw(&self.not_empty, .add, 1, .release);
        _ = #atomic_rmw(&self.not_full, .add, 1, .release);
        g.deinit();
        io.futex_wake(&self.not_empty, true);
        io.futex_wake(&self.not_full, true);
    }

    // 拿着锁：取队头
    fn take(self: *Self) T {
        const x = self.items[self.head];
        self.head = (self.head + 1) % self.items.len;
        self.len -= 1;
        _ = #atomic_rmw(&self.not_full, .add, 1, .release);
        return x;
    }
};
