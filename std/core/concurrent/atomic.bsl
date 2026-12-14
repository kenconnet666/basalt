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
    // 零长的 #Vector(2, u32) 把整个提到 8 对齐（64 位上和 u64 一样，布局不变）。
    // 换成 @align(#size_of(T)) 要等 @align 收编译期的表达式、换下一版种子（plan 第 117 行）
    _align: [0]Wide = .{},
    raw: T = #zero(T),

    const Wide = if (#size_of(T) == 8) #Vector(2, u32) else u8;

    pub fn init(v: T) Self {
        return .{ .raw = v };
    }

    pub inline fn load(self: *const Self, comptime order: Order) T {
        return #atomic_load(&self.raw, order);
    }

    pub inline fn store(self: *Self, v: T, comptime order: Order) void {
        #atomic_store(&self.raw, v, order);
    }

    // 换成 v，给旧值
    pub inline fn swap(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .xchg, v, order);
    }

    pub inline fn fetch_add(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .add, v, order);
    }

    pub inline fn fetch_sub(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .sub, v, order);
    }

    pub inline fn fetch_and(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .and_, v, order);
    }

    pub inline fn fetch_or(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .or_, v, order);
    }

    pub inline fn fetch_xor(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .xor, v, order);
    }

    pub inline fn fetch_min(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .min, v, order);
    }

    pub inline fn fetch_max(self: *Self, v: T, comptime order: Order) T {
        return #atomic_rmw(&self.raw, .max, v, order);
    }

    // 是 expected 就换成 new：成功给 null，失败给当前的值
    pub inline fn cmpxchg(self: *Self, expected: T, new: T, comptime success: Order, comptime failure: Order) ?T {
        return #atomic_cmpxchg(&self.raw, expected, new, success, failure);
    }

    // 同 cmpxchg，但可能无故失败（放在重试的循环里用，有的平台上更快）
    pub inline fn cmpxchg_weak(self: *Self, expected: T, new: T, comptime success: Order, comptime failure: Order) ?T {
        return #atomic_cmpxchg_weak(&self.raw, expected, new, success, failure);
    }
};

pub inline fn fence(comptime order: Order) void {
    #fence(order);
}

// 自旋等待时告诉 CPU（x86 的 pause）：省电、让超线程的另一半跑
pub inline fn spin_hint() void {
    #spin_hint();
}

// 独占缓存行（64 字节）：高频的锁、计数包一层，免得假共享。按 64 对齐、大小补到 64 的倍数（字段的 @align），
// 数组里相邻的两个不会在同一条缓存行上
pub const CachePadded(T: type) = struct {
    value: T @align(64),
};
