//*
无锁结构（std.md 第 2.2.5 节）：不拿锁、不睡，满了 / 空了马上返回；经 std.core.sync 用（sync.MpmcQueue……）。
- MpmcQueue(T)：有界、多生产多消费（Vyukov 的环形队列：每格一个序号，生产者、消费者各抢位置的号）
- SpscRing(T)：有界、单生产单消费（实时线程用：不睡、不分配、不拿锁；读写各一个下标，各占一条缓存行）
- MpscQueue(T)：无界、多生产单消费（Vyukov 的侵入式链表：节点由调用方给，push 一次交换；队列里有个占位节点，要在原地 init）
- AtomicStack(T)：无锁栈（Treiber；节点由调用方给，栈顶带版本号防 ABA，16 字节的 CAS）

    var q = try sync.MpmcQueue(Job).init(a, 1024);
    // 用完后调用 q.deinit(a)，提前返回也要释放。
    if (!q.push(job)) { … }                 // 满了
    while (q.pop()) |j| run(j);

侵入式的两个（MpscQueue、AtomicStack）：节点在里面时不能挪、不能放；AtomicStack 弹出的节点别的线程可能还在读它的 next
（Treiber 栈的老问题），所以节点用完放回自己的池子、不还给分配器。
*//

import std.core.mem;
import std.core.atomic.{CachePadded};

// ---------------------------------------------------------------- MpmcQueue

pub const MpmcQueue(T: type) = struct {
    const Cell = struct {
        seq: usize, // 等于位置：空着、等生产者；等于位置 + 1：有值、等消费者
        value: T,
    };

    cells: []Cell,
    mask: usize,
    head: CachePadded(usize) = .{ .value = 0 }, // 下一个取的位置
    tail: CachePadded(usize) = .{ .value = 0 }, // 下一个放的位置

    // 容量取整到 2 的幂（至少 2）
    pub fn init(a: mem.Allocator, capacity: usize) !Self {
        var cap: usize = 2;
        while (cap < capacity) cap *= 2;
        const cells = try mem.alloc(a, Cell, cap);
        for *c, i in cells, [0..) { c.seq = i; }
        return .{ .cells = cells, .mask = cap - 1 };
    }

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.cells);
    }

    // 放一个；满了返回 false
    pub fn push(self: *Self, v: T) bool {
        var pos = #atomic_load(&self.tail.value, .relaxed);
        while (true) {
            const c = &self.cells[pos & self.mask];
            const diff = #bit_cast(isize, #atomic_load(&c.seq, .acquire) -% pos);
            if (diff == 0) {
                if (#atomic_cmpxchg_weak(&self.tail.value, pos, pos + 1, .relaxed, .relaxed)) |cur| {
                    pos = cur;
                    continue;
                }
                c.value = v;
                #atomic_store(&c.seq, pos + 1, .release);
                return true;
            }
            if (diff < 0) return false; // 这格还没被取走：满了
            pos = #atomic_load(&self.tail.value, .relaxed); // 别人抢先放了：重读
        }
    }

    // 取一个；空了是 null
    pub fn pop(self: *Self) ?T {
        var pos = #atomic_load(&self.head.value, .relaxed);
        while (true) {
            const c = &self.cells[pos & self.mask];
            const diff = #bit_cast(isize, #atomic_load(&c.seq, .acquire) -% (pos + 1));
            if (diff == 0) {
                if (#atomic_cmpxchg_weak(&self.head.value, pos, pos + 1, .relaxed, .relaxed)) |cur| {
                    pos = cur;
                    continue;
                }
                const v = c.value;
                #atomic_store(&c.seq, pos + self.mask + 1, .release);
                return v;
            }
            if (diff < 0) return null; // 这格还没放：空了
            pos = #atomic_load(&self.head.value, .relaxed);
        }
    }
};

// ---------------------------------------------------------------- SpscRing

pub const SpscRing(T: type) = struct {
    buf: []T,
    mask: usize,
    head: CachePadded(usize) = .{ .value = 0 }, // 读的位置（只有消费者改）
    tail: CachePadded(usize) = .{ .value = 0 }, // 写的位置（只有生产者改）

    // 容量取整到 2 的幂（至少 2）
    pub fn init(a: mem.Allocator, capacity: usize) !Self {
        var cap: usize = 2;
        while (cap < capacity) cap *= 2;
        return .{ .buf = try mem.alloc(a, T, cap), .mask = cap - 1 };
    }

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        mem.free(a, self.buf);
    }

    // 生产者：放一个；满了返回 false
    pub fn push(self: *Self, v: T) bool {
        const t = #atomic_load(&self.tail.value, .relaxed);
        if (t -% #atomic_load(&self.head.value, .acquire) > self.mask) return false;
        self.buf[t & self.mask] = v;
        #atomic_store(&self.tail.value, t +% 1, .release);
        return true;
    }

    // 消费者：取一个；空了是 null
    pub fn pop(self: *Self) ?T {
        const h = #atomic_load(&self.head.value, .relaxed);
        if (h == #atomic_load(&self.tail.value, .acquire)) return null;
        const v = self.buf[h & self.mask];
        #atomic_store(&self.head.value, h +% 1, .release);
        return v;
    }

    // 现在有几个（两边都在动时只是个大概）
    pub fn len(self: *const Self) usize {
        return #atomic_load(&self.tail.value, .acquire) -% #atomic_load(&self.head.value, .acquire);
    }
};

// ---------------------------------------------------------------- MpscQueue

//*
无界、多生产单消费（Vyukov 的侵入式 MPSC）：节点由调用方给（`MpscQueue(T).Node{ .value = … }`），在队列里时不能挪、不能放。
队列里有个占位节点，所以要在原地 init：`var q: MpscQueue(Job) = undefined; q.init();`。
pop 偶尔在“有生产者正挂到一半”时给 null（马上就能取到，过一会儿再来）。
*//
pub const MpscQueue(T: type) = struct {
    pub const Node = struct {
        next: usize = 0,
        value: T,
    };

    head: usize, // 最后放进来的（生产者交换它）
    tail: *Node, // 下一个取的（只有消费者碰）
    stub: Node,

    pub fn init(self: *Self) void {
        self.stub = .{ .next = 0, .value = undefined };
        self.head = #int_from_ptr(&self.stub);
        self.tail = &self.stub;
    }

    pub fn push(self: *Self, n: *Node) void {
        #atomic_store(&n.next, 0, .relaxed);
        const prev = #atomic_rmw(&self.head, .xchg, #int_from_ptr(n), .acq_rel);
        #atomic_store(&#ptr_from_int(*Node, prev).next, #int_from_ptr(n), .release);
    }

    // 只有一个消费者调
    pub fn pop(self: *Self) ?*Node {
        var tail = self.tail;
        var next = #atomic_load(&tail.next, .acquire);
        if (tail == &self.stub) { // 跳过占位节点
            if (next == 0) return null;
            self.tail = #ptr_from_int(*Node, next);
            tail = self.tail;
            next = #atomic_load(&tail.next, .acquire);
        }
        if (next != 0) {
            self.tail = #ptr_from_int(*Node, next);
            return tail;
        }
        if (#int_from_ptr(tail) != #atomic_load(&self.head, .acquire)) return null; // 有生产者挂到一半
        self.push(&self.stub); // tail 是最后一个：放回占位节点，才能把 tail 交出去
        next = #atomic_load(&tail.next, .acquire);
        if (next != 0) {
            self.tail = #ptr_from_int(*Node, next);
            return tail;
        }
        return null;
    }
};

// ---------------------------------------------------------------- AtomicStack

//*
无锁栈（Treiber）：节点由调用方给（`AtomicStack(T).Node{ .value = … }`）。栈顶是 16 字节：低 64 位节点的地址、高 64 位版本号
（每次 pop 加一：别的线程弹出又压回同一个节点时 CAS 会失败，防 ABA）。弹出的节点别的线程可能还在读它的 next：用完放回自己的池子。
*//
pub const AtomicStack(T: type) = struct {
    pub const Node = struct {
        next: usize = 0,
        value: T,
    };

    // 栈顶两个字：低半是节点的地址、高半是版本号（64 位上 u128，32 位上 u64：不用 libatomic）。
    // 两个字的比较交换要按大小对齐（s390x 上 u128 照 C 只按 8 对齐、i386 上 u64 只按 4）
    @align(16) top: Word = 0,

    const Word = #Int(.unsigned, 2 * #bits(usize));
    const half = #bits(usize);
    const low: Word = (1 << half) - 1;

    pub fn push(self: *Self, n: *Node) void {
        var old = #atomic_load(&self.top, .relaxed);
        while (true) {
            #atomic_store(&n.next, (old & low) as usize, .relaxed);
            const new = (old & ~low) | (#int_from_ptr(n) as Word);
            const found_old = #atomic_cmpxchg_weak(&self.top, old, new, .release, .relaxed);
            if (found_old == null) return;
            old = found_old;
        }
    }

    pub fn pop(self: *Self) ?*Node {
        var old = #atomic_load(&self.top, .acquire);
        while (true) {
            const p = (old & low) as usize;
            if (p == 0) return null;
            const next = #atomic_load(&#ptr_from_int(*Node, p).next, .relaxed);
            const new = ((old >> half) +% 1) << half | (next as Word);
            const found_old2 = #atomic_cmpxchg_weak(&self.top, old, new, .acquire, .acquire);
            if (found_old2 == null) return #ptr_from_int(*Node, p);
            old = found_old2;
        }
    }

    pub fn is_empty(self: *const Self) bool {
        return #atomic_load(&self.top, .acquire) & 0xFFFFFFFFFFFFFFFF == 0;
    }
};
