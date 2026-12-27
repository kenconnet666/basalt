//*
原子（std.md 第 2.3 节）：Atomic(T) 包着编译器的原子内建（#atomic_load / store / rmw / cmpxchg 收 *T）。
内存序写全名：.relaxed .acquire .release .acq_rel .seq_cst；不合法的组合（load 用 .release）编译期报错。

    var hits: atomic.Atomic(u64) = .{};
    _ = hits.fetch_add(1, .relaxed);
    if (ready.load(.acquire)) { … }

边界：T 是 8 / 16 / 32 / 64 / 128 位的整数、bool、指针、枚举、浮点（编译期查）；16 字节的用 cmpxchg16b；
cmpxchg 有强弱两种（弱的可能无故失败，放循环里用），成功给 null、失败给当前的值。
*//

pub const Order = enum { relaxed, acquire, release, acq_rel, seq_cst };

pub const Atomic(T: type) = struct {
    // 原子操作要按大小对齐：8 字节的在 i386 上照 C 只按 4 对齐（cmpxchg8b、movq 在那样的地址上不保证原子），
    // 16 字节的 cmpxchg16b 要 16 对齐——按大小提（64 位上 u64 本来就是 8，布局不变）
    raw: T @align(#size_of(T)) = #zero(T),

    pub fn init(v: T) Self {
        return .{ .raw = v };
    }

    @inline(.always)
    @also_called("get", "read")
    pub fn load(self: *const Self, comptime order: Order) T {
        return #atomic_load(&self.raw, order);
    }

    @inline(.always)
    @also_called("set", "write")
    pub fn store(self: *Self, v: T, comptime order: Order) void {
        #atomic_store(&self.raw, v, order);
    }

    // 换成 v，给旧值
    @inline(.always)
    @also_called("exchange", "get_and_set")
    pub fn swap(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .xchg, v, order);
    }

    @inline(.always)
    @also_called("add", "increment", "inc")
    pub fn fetch_add(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .add, v, order);
    }

    @inline(.always)
    @also_called("sub", "decrement", "dec")
    pub fn fetch_sub(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .sub, v, order);
    }

    @inline(.always)
    @also_called("and")
    pub fn fetch_and(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .and_, v, order);
    }

    @inline(.always)
    @also_called("or")
    pub fn fetch_or(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .or_, v, order);
    }

    @inline(.always)
    pub fn fetch_xor(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .xor, v, order);
    }

    @inline(.always)
    pub fn fetch_min(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .min, v, order);
    }

    @inline(.always)
    pub fn fetch_max(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .max, v, order);
    }

    // 是 expected 就换成 new：成功给 null，失败给当前的值
    @inline(.always)
    @also_called(
        "compare_exchange", "compare_exchange_strong", "compare_and_swap", "compare_and_set", "cas", "cmpxchg_strong"
    )
    pub fn cmpxchg(self: *Self, expected: T, new: T, comptime success: Order, comptime failure: Order) ?T {
        return #atomic_cmpxchg(&self.raw, expected, new, success, failure);
    }

    // 同 cmpxchg，但可能无故失败（放在重试的循环里用，有的平台上更快）
    @inline(.always)
    @also_called("compare_exchange_weak")
    pub fn cmpxchg_weak(self: *Self, expected: T, new: T, comptime success: Order, comptime failure: Order) ?T {
        return #atomic_cmpxchg_weak(&self.raw, expected, new, success, failure);
    }
};

@inline(.always)
pub fn fence(comptime order: Order) void {
    #fence(order);
}

// 自旋等待时告诉 CPU（x86 的 pause）：省电、让超线程的另一半跑
@inline(.always)
pub fn spin_hint() void {
    #spin_hint();
}

// 独占缓存行（64 字节）：高频的锁、计数包一层，免得假共享。按 64 对齐、大小补到 64 的倍数（字段的 @align），
// 数组里相邻的两个不会在同一条缓存行上
pub const CachePadded(T: type) = struct {
    value: T @align(64),
};
