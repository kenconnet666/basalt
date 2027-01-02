//*
std.core.random：伪随机数（自己定的，2026-12-23）。给了种子就是确定的一串：同一个种子在哪台机器、哪个版本上都一样
（游戏的回放、测试里造数据、模拟要这个）。std.core 不碰系统：种子由调用方给，要“每次不一样”时拿系统的随机数当种子
（`random.Random.init(io.random_seed())`）。**不能用来做密钥、令牌**：那些直接用 `io.random_bytes`。

    var rng = random.Random.init(42);
    const roll = rng.range(i32, 1, 7);        // 1 到 6
    const one = xs[rng.index(xs.len)];        // 随便一项（xs 可能是空的用 pick）
    const t = rng.float();                    // [0, 1)
    rng.shuffle(cards);
    const who = rng.pick(names) ?? "nobody";
    var worker = rng.split();                 // 给别的线程一串不重叠的

算法是 xoshiro256++（Zig 的 DefaultPrng、Rust 的 SmallRng 也是它）：状态 256 位、周期 2^256 − 1、一次几个位运算；
种子用 splitmix64 铺开（作者推荐的做法：相近的种子也给出不相干的状态）。有范围的整数用 Lemire 的乘法取法，没有取模的偏。
参考：https://prng.di.unimi.it/xoshiro256plusplus.c ，Lemire《Fast Random Integer Generation in an Interval》。
*//

import std.core.mem;
import std.core.testing;

@instead("from_os", "from_entropy", "seeded", "default", "auto", "thread_rng", "Random.init(io.random_seed())")
pub const Random = struct {
    s: [4]u64,

    /// 同一个种子给同一串；要每次运行不一样的，种子用系统给的：random.Random.init(io.random_seed())
    @also_called("with_seed", "new", "seed")
    pub fn init(seed: u64) Random {
        var x = seed;
        var s: [4]u64 = undefined;
        for *v in s {
            x +%= 0x9e3779b97f4a7c15;
            var z = x;
            z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
            z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
            v.* = z ^ (z >> 31);
        }
        return .{ .s };
    }

    /// 下一个 64 位的数（每一位都能用）
    pub fn next(self: *Random) u64 {
        const s = &self.s;
        const out = #rotl(s[0] +% s[3], 23) +% s[0];
        const t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = #rotl(s[3], 45);
        return out;
    }

    /// T 的整个范围里均匀的一个整数（8 到 128 位，带不带符号都行）
    pub fn int(self: *Random, T: type) T {
        const bits = comptime #bits(T);
        const U = #Int(.unsigned, bits);
        if (comptime bits > 64) {
            const wide = (self.next() as u128) << 64 | self.next() as u128;
            return #bit_cast(T, #trunc(U, wide));
        }
        if (comptime bits == 64) return #bit_cast(T, self.next());
        return #bit_cast(T, #trunc(U, self.next() >> (64 - bits))); // 高位：和别的生成器换着用时也稳妥
    }

    /// [0, n) 里均匀的一个；n 是 0 时给 0
    pub fn below(self: *Random, n: u64) u64 {
        if (n == 0) return 0;
        var m = (self.next() as u128) * (n as u128);
        var low = #trunc(u64, m);
        if (low < n) { // 2^64 不是 n 的整数倍：多出来的那一截重抽，不然前面的数多一点机会
            const spare = (0 -% n) % n;
            while (low < spare) {
                m = (self.next() as u128) * (n as u128);
                low = #trunc(u64, m);
            }
        }
        return #trunc(u64, m >> 64);
    }

    /// 一个下标：[0, n) 里均匀的一个，xs[rng.index(xs.len)]；n 是 0 时给 0（只要那一项的用 pick）
    @also_called("gen_index", "random_index", "next_index")
    pub fn index(self: *Random, n: usize) usize {
        return self.below(n as u64) as usize;
    }

    /// [lo, hi) 里均匀的一个数：整数（不超过 64 位）、浮点；整数 hi <= lo 时给 lo
    @also_called(
        "between", "int_range", "rand_range", "gen_range", "randint", "uniform", "next_int", "in_range", "int_n"
    )
    pub fn range(self: *Random, T: type, lo: T, hi: T) T {
        if (comptime #type_kind(T) == .float) // [lo, hi)：浮点的
            return lo + (if (T == f64) self.float() else self.float32() as T) * (hi - lo);
        const bits = comptime #bits(T);
        if (comptime bits > 64) #compile_error("Random.range: at most 64 bits (take two 'int(u64)' for more)");
        if (hi <= lo) return lo;
        const U = #Int(.unsigned, bits);
        const span = #bit_cast(U, hi -% lo) as u64;
        return lo +% #bit_cast(T, #trunc(U, self.below(span)));
    }

    /// [0, 1) 里均匀的一个（53 位：f64 装得下的全部精度）
    @also_called("float64", "double", "next_double", "next_float", "random", "uniform", "rand")
    pub fn float(self: *Random) f64 {
        return (self.next() >> 11) as f64 * (1.0 / 9007199254740992.0);
    }

    /// 同 float，f32 的（24 位）
    pub fn float32(self: *Random) f32 {
        return (self.next() >> 40) as f32 * (1.0 / 16777216.0);
    }

    /// 有 p 的机会是 true（p 不到 0 总是 false，1 以上总是 true）
    pub fn chance(self: *Random, p: f64) bool {
        return self.float() < p;
    }

    /// 标准正态分布的一个（均值 0、标准差 1）：要别的就 mean + sd * rng.normal()。Marsaglia 的极坐标法
    pub fn normal(self: *Random) f64 {
        while (true) {
            const u = 2 * self.float() - 1;
            const v = 2 * self.float() - 1;
            const r = u * u + v * v;
            if (r > 0 and r < 1) return u * #sqrt(-2 * #log(r) / r);
        }
    }

    /// 填满 buf
    @also_called("fill", "fill_bytes", "random_bytes")
    pub fn bytes(self: *Random, buf: []u8) void {
        var i: usize = 0;
        while (i < buf.len) {
            var x = self.next();
            const n = #min(8, buf.len - i);
            for *b in buf[i .. i + n] {
                b.* = #trunc(u8, x);
                x >>= 8;
            }
            i += n;
        }
    }

    /// 原地打乱：每种排法的机会一样（Fisher–Yates）
    pub fn shuffle(self: *Random, xs: []$T) void {
        var i = xs.len;
        while (i > 1) {
            i -= 1;
            const j = self.index(i + 1);
            const t = xs[i];
            xs[i] = xs[j];
            xs[j] = t;
        }
    }

    /// 随便挑一个；空的给 null
    @also_called("choice", "choose", "random_element", "choose_one")
    pub fn pick(self: *Random, xs: []const $T) ?T {
        if (xs.len == 0) return null;
        return xs[self.index(xs.len)];
    }

    /// 照份量挑，给挑中的是第几个：items[r.weighted(&.{ 70, 25, 5 }).!] 一百次里大约七十次是头一个。份量不用加起来是一或者一百，
    /// 负的当零；全是零、一个都没有的是 null
    @also_called(
        "weighted_choice", "pick_weighted", "choices", "weighted_index", "choose_weighted", "weighted_pick",
        "weighted_random"
    )
    pub fn weighted(self: *Random, weights: []const $T) ?usize {
        var all: f64 = 0;
        for w in weights { all += #max(w as f64, 0); }
        if (!(all > 0)) return null;
        var left = self.float() * all;
        var last: ?usize = null; // 舍入差那么一点、走到头还没挑中的：最后一个有份的
        for w, i in weights, [0..) {
            if (!(w as f64 > 0)) continue;
            left -= w as f64;
            if (left < 0) return i;
            last = i;
        }
        return last;
    }

    /// 从 xs 里抽 n 个、不重复（位置不重复：xs 里本来就有一样的不管），先后也是随机的，从 a 分配；不够 n 个就全给
    @also_called("choose_multiple", "sample_n", "pick_n", "pick_many", "random_sample", "choose_n")
    pub fn sample(self: *Random, a: mem.Allocator, xs: []const $T, n: usize) []T {
        const out = mem.dupe(a, T, xs[0..#min(n, xs.len)]);
        for i in [out.len..xs.len) { // 蓄水池：后面来的每个都有 n / (i + 1) 的机会换掉一个
            const k = self.index(i + 1);
            if (k < out.len) out[k] = xs[i];
        }
        self.shuffle(out);
        return out;
    }

    /// 平均每秒来 rate 次的事，下一次还要等多久（指数分布）：顾客到店、粒子衰变、模拟请求
    @also_called("expovariate", "exp_rand", "next_exponential")
    pub fn exponential(self: *Random, rate: f64) f64 {
        return -#log(1 - self.float()) / rate;
    }

    /// 平均来 mean 次的事，这一回来了几次（泊松分布）
    @also_called("next_poisson", "poissonvariate")
    pub fn poisson(self: *Random, mean: f64) u64 {
        if (!(mean > 0)) return 0;
        if (mean < 10) { // 一次次地等，看这段时间里来了几次
            const end = #exp(-mean);
            var n: u64 = 0;
            var t = self.float();
            while (t > end) : (n += 1) t *= self.float();
            return n;
        }
        // 多的一次次等太慢：Hörmann 1993 的 PTRS（numpy 也用它），平均掷一点几回就中
        const b = 0.931 + 2.53 * #sqrt(mean);
        const a = -0.059 + 0.02483 * b;
        const lean = 1.1239 + 1.1328 / (b - 3.4);
        while (true) {
            const u = self.float() - 0.5;
            const v = self.float();
            const edge = 0.5 - #abs(u);
            const k = #floor((2 * a / edge + b) * u + mean + 0.43);
            if (edge >= 0.07 and v <= 0.9277 - 3.6224 / (b - 2)) return k as u64;
            if (k < 0 or edge < 0.013 and v > edge) continue;
            if (#log(v * lean / (a / (edge * edge) + b)) <= k * #log(mean) - mean - log_factorial(k)) return k as u64;
        }
    }

    /// 分出一串不重叠的：给回现在这一串的一份，自己往前跳 2^128 步（够分 2^128 次、每份 2^128 个数）。
    /// 几个线程各用各的：`var mine = shared.split();`
    pub fn split(self: *Random) Random {
        const mine = self.*;
        var t: [4]u64 = .{ 0, 0, 0, 0 };
        const jump = [_]u64{ 0x180ec6d33cfd0aba, 0xd5a61266f0c9392c, 0xa9582618e03fc9aa, 0x39abdc4529b1661c };
        for j in jump {
            for b in [0..64) {
                if (j >> b & 1 != 0) {
                    for *x, i in t, [0..) { x.* ^= self.s[i]; }
                }
                _ = self.next();
            }
        }
        self.s = t;
        return mine;
    }
};

// ln(k!)，k 是整数：小的一个个加，大的用斯特林公式
fn log_factorial(k: f64) f64 {
    if (k < 16) {
        var all: f64 = 0;
        for i in [2 .. k as u32] { all += #log(i as f64); }
        return all;
    }
    const r = 1 / (k * k);
    return (k + 0.5) * #log(k) - k + 0.918938533204672742 + (1.0 / 12 - (1.0 / 360 - r / 1260) * r) / k;
}

test "xoshiro256++：和作者的参考实现一样的数；种子经 splitmix64 铺开" {
    var r = Random{ .s = .{ 1, 2, 3, 4 } };
    const first = [_]u64{
        41943041, 58720359, 3588806011781223, 3591011842654386, 9228616714210784205, 9973669472204895162
    };
    for want in first {
        try #expect(r.next() == want);
    }
    var z = Random.init(0);
    try #expect(z.s[0] == 0xe220a8397b1dcdaf and z.s[3] == 0xf88bb8a8724c81ec);
    try #expect(z.next() == 0x53175d61490b23df and z.next() == 0x61da6f3dc380d507);
}

test "有范围的整数：同一个种子同一串；都落在范围里，每个值都抽得到；空的范围给下界" {
    var r = Random.init(42);
    const below_ten = [_]u64{ 8, 3, 9, 7, 7, 5, 1, 6, 2, 9, 5, 8 };
    for want in below_ten {
        try #expect(r.below(10) == want);
    }
    var seen: [6]u32 = .{ 0, 0, 0, 0, 0, 0 };
    for _ in [0..6000) {
        const v = r.range(i32, -2, 4);
        try #expect(v >= -2 and v < 4);
        seen[(v + 2) as usize] += 1;
    }
    for n in seen { try #expect(n > 800 and n < 1200); } // 每个 1000 上下
    try #expect(r.range(i8, 5, 5) == 5
        and r.range(u8, 9, 3) == 9
        and r.below(0) == 0
        and r.index(0) == 0
        and r.index(3) < 3);
    // 整个范围的：两头都到得了（-128..127 铺满的窄类型）
    var lo: i8 = 0;
    var hi: i8 = 0;
    for _ in [0..4000) {
        const v = r.int(i8);
        lo = #min(lo, v);
        hi = #max(hi, v);
    }
    try #expect(lo == -128 and hi == 127);
    try #expect(r.int(u128) >> 64 != 0); // 高一半也有东西
    const full = r.range(u64, 0, 0xffff_ffff_ffff_ffff);
    try #expect(full < 0xffff_ffff_ffff_ffff);
}

test "浮点：[0, 1)，平均在一半上下；正态的均值、方差对得上；chance 的两头" {
    var r = Random.init(7);
    try #expect(r.float() == 0.05536043647833311 and r.float() == 0.17211585444811772);
    var sum: f64 = 0;
    var sum32: f32 = 0;
    for _ in [0..20000) {
        const x = r.float();
        const y = r.float32();
        try #expect(x >= 0 and x < 1 and y >= 0 and y < 1);
        sum += x;
        sum32 += y;
    }
    try #expect(#abs(sum / 20000 - 0.5) < 0.01 and #abs(sum32 / 20000 - 0.5) < 0.01);
    var mean: f64 = 0;
    var square: f64 = 0;
    for _ in [0..20000) {
        const x = r.normal();
        mean += x;
        square += x * x;
    }
    try #expect(#abs(mean / 20000) < 0.03 and #abs(square / 20000 - 1) < 0.05);
    try #expect(!r.chance(0) and r.chance(1));
}

test "浮点的范围：落在 [lo, hi) 里，平均在中间" {
    var r = Random.init(3);
    var sum: f64 = 0;
    for _ in [0..4000) {
        const x = r.range(f32, -2, 6);
        try #expect(x >= -2 and x < 6);
        sum += x;
    }
    try #expect(#abs(sum / 4000 - 2) < 0.2 and r.range(f64, 1, 2) >= 1);
}

test "打乱、挑一个、填字节、分出不重叠的一串" {
    var r = Random.init(1);
    var xs = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    r.shuffle(&xs);
    var mask: u32 = 0;
    var moved = false;
    for x, i in xs, [0..) {
        mask |= (1 as u32) << (x as u5);
        moved = moved or x as usize != i;
    }
    try #expect(mask == 0x3ff and moved); // 还是那十个，换了位置
    const none: []const u8 = &.{};
    try #expect(r.pick(none) == null and r.pick(xs[0..1]).! == xs[0]);
    var buf: [13]u8 = undefined;
    buf.fill(0);
    r.bytes(&buf);
    var any: u8 = 0;
    for b in buf[8..] { any |= b; }
    try #expect(any != 0); // 不满 8 个的尾巴也填了
    // split：给回的那份接着原来的走，自己跳到 2^128 步以后（和参考实现的 jump 一样）
    var a = Random.init(42);
    var same = Random.init(42);
    var b = a.split();
    try #expect(b.next() == same.next());
    try #expect(a.next() == 0xc0b6f4be293b1ae5);
}

test "照份量挑：次数和份量成比例，没份的不会中；都没份是 null" {
    var r = Random.init(5);
    var got = [_]u32{ 0, 0, 0, 0 };
    for _ in [0..40_000) { got[r.weighted(&[_]u32{ 70, 0, 25, 5 }).!] += 1; }
    try #expect(got[1] == 0 and got[0] in [27_500..28_500] and got[2] in [9_600..10_400] and got[3] in [1_850..2_150]);
    try #expect(r.weighted(&[_]f64{ 0, -1 }) == null
        and r.weighted(&[_]f64{}) == null
        and r.weighted(&[_]i32{ 0, 3 }) == 1);
}

test "抽几个不重复的：每个被抽中的机会一样；不够就全给" {
    const a = testing.allocator();
    var r = Random.init(9);
    const xs = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    var got = #zero([10]u32);
    var first = #zero([10]u32);
    for _ in [0..20_000) {
        const some = r.sample(a, &xs, 3);
        defer mem.free(a, some);
        try #expect(some.len == 3 and some[0] != some[1] and some[1] != some[2] and some[0] != some[2]);
        for x in some { got[x] += 1; }
        first[some[0]] += 1;
    }
    for n, m in got, first { try #expect(n in [5_750..6_250] and m in [1_850..2_150]); }
    const all = r.sample(a, &xs, 50);
    defer mem.free(a, all);
    all.sort();
    try #expect(all.eql(&xs));
}

test "指数、泊松：平均数、散开多少都对得上" {
    var r = Random.init(3);
    var sum: f64 = 0;
    for _ in [0..50_000) { sum += r.exponential(4); }
    try #expect(#abs(sum / 50_000 - 0.25) < 0.005);
    for mean in [_]f64{ 0.5, 4, 9.9, 10.1, 60, 5000 } { // 平均数和方差都是 mean
        var s: f64 = 0;
        var q: f64 = 0;
        for _ in [0..40_000) { const k = r.poisson(mean) as f64; s += k; q += (k - mean) ** 2; }
        try #expect(#abs(s / 40_000 - mean) < #sqrt(mean / 40_000) * 5 and #abs(q / 40_000 / mean - 1) < 0.05);
    }
    try #expect(r.poisson(0) == 0 and r.poisson(-1) == 0);
}
