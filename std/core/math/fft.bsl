//*
傅里叶变换（std.core.fft，2027-01-01 自己定的；std.md 第 4 节）：认音高、画频谱、大卷积。

    const ys = fft.forward_real(a, samples);        // n 个实数 → n/2 + 1 个复数：第 k 个是 k * 采样率 / n 赫兹
    const loud = ys[k].abs();
    const plan = fft.Plan(f32).init(a, 1024);       // 一样长的要算很多次：系数只算一遍
    defer plan.deinit();
    plan.forward(xs);                               // 就地换掉；plan.inverse(xs) 换回来（已经除过 n）
    const real = fft.RealPlan(f32).init(a, 1024);   // 实数的、一段段切着看：real.forward(part, out) 不分配
    fft.Window.hann.apply(samples);                 // 切一段出来看频谱之前先加窗，不然边上的断口会漏到别的频率里
    const out = fft.convolve(a, signal, kernel);    // 长的卷积：n log n

正变换是 X[k] = Σ x[t] e^(-2πi kt/n)，不除；逆变换除以 n（同 numpy、FFTW 的正向）。长度随便：2 的幂最快
（Stockham，一次分四份、不用倒位重排），别的长度换成一次 2 的幂的卷积（Bluestein），慢四五倍、一样准。
实数的那两个把相邻两个实数当一个复数算，快一倍。系数用 f64 的正余弦算，再舍到 T。
*//

import std.core.mem;
import std.core.math;

/// 一种长度的系数和草稿。一个 Plan 不能几个线程同时用（草稿是它的）：各 init 一个
@also_called("FftPlan", "Planner", "FFT", "Fft")
pub const Plan(T: type) = struct {
    a: mem.Allocator,
    n: usize,
    turns: []Complex(T), // e^(-2πi k/m)，m 是里面那次 2 的幂的长度
    spare: []Complex(T), // 草稿：和 turns 一样长；Bluestein 的再加一份输入
    chirp: []Complex(T) = &.{}, // n 不是 2 的幂时：e^(-πi k²/n)
    kernel: []Complex(T) = &.{}, // 同上：chirp 的共轭补成一圈、变换好了的

    pub fn init(a: mem.Allocator, n: usize) Self {
        if (n == 0) #panic("fft: a transform of nothing");
        if (n.is_power_of_two()) {
            return .{ .a, .n, .turns = circle(T, a, n), .spare = mem.alloc(a, Complex(T), n) };
        }
        var m: usize = 1;
        while (m < 2 * n - 1) m *= 2;
        var self = Self{
            .a, .n, .turns = circle(T, a, m), .spare = mem.alloc(a, Complex(T), 2 * m),
            .chirp = mem.alloc(a, Complex(T), n), .kernel = mem.alloc(a, Complex(T), m)
        };
        for *x, k in self.chirp, [0..) { // k² 先对 2n 取余：直接乘 π 的话，k 大了尾数不够
            x.* = on_circle(T, (k as u128 * k as u128 % (2 * n) as u128) as f64 / (2 * n) as f64);
        }
        for *x in self.kernel { x.* = .zero; }
        for x, k in self.chirp, [0..) {
            self.kernel[k] = x.conj();
            if (k != 0) self.kernel[m - k] = x.conj();
        }
        power_of_two(T, self.kernel, self.spare[0..m], self.turns);
        return self;
    }

    pub fn deinit(self: *const Self) void {
        for xs in [_][]Complex(T){ self.turns, self.spare, self.chirp, self.kernel } { mem.free(self.a, xs); }
    }

    /// 就地做正变换；xs 的长度就是 init 时给的
    @also_called("fft", "execute", "process", "transform", "run")
    pub fn forward(self: *const Self, xs: []Complex(T)) void {
        if (xs.len != self.n) #panic($"fft: this plan is for {self.n} values, got {xs.len}");
        if (self.chirp.len == 0) return power_of_two(T, xs, self.spare, self.turns);
        const m = self.kernel.len;
        const ys = self.spare[m..];
        for *y, x, w in ys[0..self.n], xs, self.chirp { y.* = x * w; }
        for *y in ys[self.n..] { y.* = .zero; }
        power_of_two(T, ys, self.spare[0..m], self.turns);
        for *y, k in ys, self.kernel { y.* = (y.* * k).conj(); } // 取共轭再正着变换一次，就是逆变换（差一个共轭和 m 倍）
        power_of_two(T, ys, self.spare[0..m], self.turns);
        const scale = 1 / m as T;
        for *x, y, w in xs, ys[0..self.n], self.chirp { x.* = y.conj() * w * scale; }
    }

    /// 就地做逆变换，除过 n：inverse(forward(xs)) 就是 xs
    @also_called("ifft", "backward")
    pub fn inverse(self: *const Self, xs: []Complex(T)) void {
        for *x in xs { x.* = x.conj(); }
        self.forward(xs);
        const scale = 1 / self.n as T;
        for *x in xs { x.* = x.conj() * scale; }
    }
};

// 转 part 圈（顺时针）的单位复数
fn on_circle(T: type, part: f64) Complex(T) {
    const g = -2 * math.pi * part;
    return .{ .re = #cos(g as f64) as T, .im = #sin(g as f64) as T };
}

fn circle(T: type, a: mem.Allocator, n: usize) []Complex(T) {
    const out = mem.alloc(a, Complex(T), n);
    for *x, k in out, [0..) { x.* = on_circle(T, k as f64 / n as f64); }
    return out;
}

// Stockham：每一趟把 n 分成四份，结果按自然的次序写到另一块里，x、y 轮着当源。turns 是整圈，一趟里隔 s 个取一个
fn power_of_two(T: type, xs: []Complex(T), spare: []Complex(T), turns: []const Complex(T)) void {
    var from = xs;
    var to = spare;
    var n = xs.len;
    var s: usize = 1;
    while (n >= 4) {
        if (s >= comptime lanes(T) / 2) quarter_wide(T, n, s, from.ptr, to.ptr, turns.ptr)
        else quarter(T, n, s, from.ptr, to.ptr, turns.ptr);
        .{ from, to } = .{ to, from };
        n /= 4;
        s *= 4;
    }
    if (n == 2) { // 剩一趟两份的：就地
        for *x, *y in from[0..s], from[s .. 2 * s] { .{ x.*, y.* } = .{ x.* + y.*, x.* - y.* }; }
    }
    if (from.ptr != xs.ptr) mem.copy(xs, from);
}

fn quarter(
    T: type, n: usize, s: usize, noalias x: [*]const Complex(T), noalias y: [*]Complex(T), turns: [*]const Complex(T)
) void {
    const m = n / 4;
    for p in [0..m) {
        const w1 = turns[p * s];
        const w2 = turns[2 * p * s];
        const w3 = turns[3 * p * s];
        const from = x + s * p;
        const to = y + s * 4 * p;
        for q in [0..s) {
            const a = from[q];
            const b = from[q + s * m];
            const c = from[q + s * 2 * m];
            const d = from[q + s * 3 * m];
            const even = a + c;
            const odd = a - c;
            const other = b + d;
            const turned = Complex(T){ .re = d.im - b.im, .im = b.re - d.re }; // i * (b - d)
            to[q] = even + other;
            to[q + s] = w1 * (odd - turned);
            to[q + 2 * s] = w2 * (even - other);
            to[q + 3 * s] = w3 * (odd + turned);
        }
    }
}

// quarter 的里层循环一次算几个：一个向量里实部、虚部挨着放，同内存里的样子。乘 w 是 z * w.re + 换过位的 z * (-w.im, w.im)
fn quarter_wide(
    T: type, n: usize, s: usize, noalias x: [*]const Complex(T), noalias y: [*]Complex(T), turns: [*]const Complex(T)
) void {
    const N = comptime lanes(T);
    const m = n / 4;
    for p in [0..m) {
        const w1 = Turn(T, N).of(turns[p * s]);
        const w2 = Turn(T, N).of(turns[2 * p * s]);
        const w3 = Turn(T, N).of(turns[3 * p * s]);
        const from = x + s * p;
        const to = y + s * 4 * p;
        var q: usize = 0;
        while (q < s) : (q += N / 2) {
            const a = pairs(T, N, from + q);
            const b = pairs(T, N, from + q + s * m);
            const c = pairs(T, N, from + q + s * 2 * m);
            const d = pairs(T, N, from + q + s * 3 * m);
            const even = a + c;
            const odd = a - c;
            const other = b + d;
            const turned = swapped(T, N, b - d) * comptime signs(T, N); // i * (b - d)
            put(T, N, to + q, even + other);
            put(T, N, to + q + s, w1.mul(odd - turned));
            put(T, N, to + q + 2 * s, w2.mul(even - other));
            put(T, N, to + q + 3 * s, w3.mul(odd + turned));
        }
    }
}

fn Turn(T: type, comptime N: usize) type {
    return struct {
        re: #Vector(N, T), im: #Vector(N, T),

        @inline(.always)
        fn of(w: Complex(T)) Self {
            return .{ .re = #splat(#Vector(N, T), w.re), .im = #splat(#Vector(N, T), w.im) * comptime signs(T, N) };
        }

        @inline(.always)
        fn mul(self: Self, z: #Vector(N, T)) #Vector(N, T) { return z * self.re + swapped(T, N, z) * self.im; }
    };
}

@inline(.always)
fn pairs(T: type, comptime N: usize, p: [*]const Complex(T)) #Vector(N, T) {
    return #load(#Vector(N, T), (p as [*]const T)[0..N]);
}

@inline(.always)
fn put(T: type, comptime N: usize, p: [*]Complex(T), z: #Vector(N, T)) void { #store((p as [*]T)[0..N], z); }

// (re, im) → (im, re)
@inline(.always)
fn swapped(T: type, comptime N: usize, z: #Vector(N, T)) #Vector(N, T) {
    const order = comptime neighbors(N);
    return #shuffle(z, z, order);
}

fn neighbors(comptime N: usize) [N]i32 {
    var out: [N]i32 = undefined;
    for *x, i in &out, [0..) { x.* = (i ^ 1) as i32; }
    return out;
}

// (-1, 1, -1, 1…)
fn signs(T: type, comptime N: usize) #Vector(N, T) {
    var out: [N]T = undefined;
    for *x, i in &out, [0..) { x.* = if (i % 2 == 0) -1 else 1; }
    return #load(#Vector(N, T), &out);
}

/// 一次性的正变换：给新的一份，xs 不动。长度随便
@also_called("fft", "dft")
pub fn forward(a: mem.Allocator, xs: []const Complex($T)) []Complex(T) {
    const out = mem.dupe(a, Complex(T), xs);
    if (xs.len == 0) return out;
    const plan = Plan(T).init(a, xs.len);
    defer plan.deinit();
    plan.forward(out);
    return out;
}

/// 一次性的逆变换（除过 n）
@also_called("ifft", "backward")
pub fn inverse(a: mem.Allocator, ys: []const Complex($T)) []Complex(T) {
    const out = mem.dupe(a, Complex(T), ys);
    if (ys.len == 0) return out;
    const plan = Plan(T).init(a, ys.len);
    defer plan.deinit();
    plan.inverse(out);
    return out;
}

/// 实数的，一种长度要算很多次时用（一段段切着看频谱）：系数只算一遍，每次不分配。一个不能几个线程同时用
@also_called("RealFft", "RealFftPlan", "RealFFT")
pub const RealPlan(T: type) = struct {
    a: mem.Allocator,
    n: usize,
    plan: Plan(T), // 双数长的：相邻两个实数当一个复数，只有一半长
    turned: []Complex(T), // -i * e^(-2πi k/n)，拆开两半用；单数长的是空的
    room: []Complex(T), // 草稿

    pub fn init(a: mem.Allocator, n: usize) Self {
        if (n % 2 != 0) return .{ .a, .n, .plan = .init(a, n), .turned = &.{}, .room = mem.alloc(a, Complex(T), n) };
        if (n == 0) #panic("fft: a transform of nothing");
        const turned = mem.alloc(a, Complex(T), n / 4 + 1);
        for *x, k in turned, [0..) { x.* = on_circle(T, k as f64 / n as f64 + 0.25); }
        return .{ .a, .n, .plan = .init(a, n / 2), .turned, .room = mem.alloc(a, Complex(T), n / 2) };
    }

    pub fn deinit(self: *const Self) void {
        self.plan.deinit();
        mem.free(self.a, self.turned);
        mem.free(self.a, self.room);
    }

    /// n 个采样的频谱写进 out：n/2 + 1 个（另一半是它们的共轭，不给）
    @also_called("rfft", "forward_real", "execute", "process", "transform")
    pub fn forward(self: *const Self, xs: []const T, out: []Complex(T)) void {
        self.fits(xs.len, out.len);
        if (self.turned.len == 0) {
            for *w, x in self.room, xs { w.* = .{ .re = x }; }
            self.plan.forward(self.room);
            return mem.copy(out, self.room[0..out.len]);
        }
        const half = self.n / 2;
        for *w, k in out[0..half], [0..) { w.* = .{ .re = xs[2 * k], .im = xs[2 * k + 1] }; }
        self.plan.forward(out[0..half]);
        const first = out[0];
        out[0] = .{ .re = first.re + first.im };
        out[half] = .{ .re = first.re - first.im };
        for k in [1 .. half / 2 + 1) { // 拆开：偶数位的和奇数位的各是一半长的变换
            const x = out[k];
            const y = out[half - k].conj();
            const even = (x + y) * 0.5;
            const odd = self.turned[k] * ((x - y) * 0.5);
            out[k] = even + odd;
            out[half - k] = (even - odd).conj();
        }
    }

    /// forward 的反面：ys 是它给的那 n/2 + 1 个，n 个采样写进 out（除过 n）
    @also_called("irfft", "inverse_real", "backward")
    pub fn inverse(self: *const Self, ys: []const Complex(T), out: []T) void {
        self.fits(out.len, ys.len);
        const room = self.room;
        if (self.turned.len == 0) {
            for *w, k in room, [0..) { w.* = if (k < ys.len) ys[k] else ys[self.n - k].conj(); }
            self.plan.inverse(room);
            for *x, w in out, room { x.* = w.re; }
            return;
        }
        const half = self.n / 2;
        room[0] = .{ .re = (ys[0].re + ys[half].re) * 0.5, .im = (ys[0].re - ys[half].re) * 0.5 };
        for k in [1 .. half / 2 + 1) { // forward 里拆开的那一步倒着走
            const x = ys[k];
            const y = ys[half - k].conj();
            const even = (x + y) * 0.5;
            const odd = self.turned[k].conj() * ((x - y) * 0.5);
            room[k] = even + odd;
            room[half - k] = (even - odd).conj();
        }
        self.plan.inverse(room);
        for w, k in room, [0..) {
            out[2 * k] = w.re;
            out[2 * k + 1] = w.im;
        }
    }

    fn fits(self: *const Self, samples: usize, values: usize) void {
        if (samples != self.n or values != self.n / 2 + 1)
            #panic($"fft: {self.n} samples have {self.n / 2 + 1} values, got {samples} and {values}");
    }
};

/// 实数的正变换：n 个采样给 n/2 + 1 个（另一半是它们的共轭，不给）。第 0 个是总和，第 k 个是每 n 个采样转 k 圈的那份。
/// 一样长的要算很多次用 RealPlan
@also_called("rfft", "real_fft", "fft_real", "spectrum")
pub fn forward_real(a: mem.Allocator, xs: []const $T) []Complex(T) {
    const out = mem.alloc(a, Complex(T), if (xs.len == 0) 0 else xs.len / 2 + 1);
    if (xs.len == 0) return out;
    const plan = RealPlan(T).init(a, xs.len);
    defer plan.deinit();
    plan.forward(xs, out);
    return out;
}

/// forward_real 的反面：ys 是它给的那 n/2 + 1 个，n 是原来有几个采样
@also_called("irfft", "real_ifft", "ifft_real", "backward_real")
pub fn inverse_real(a: mem.Allocator, ys: []const Complex($T), n: usize) []T {
    if (n != 0 and ys.len != n / 2 + 1) #panic($"fft: {n} samples have {n / 2 + 1} values, got {ys.len}");
    const out = mem.alloc(a, T, n);
    if (n == 0) return out;
    const plan = RealPlan(T).init(a, n);
    defer plan.deinit();
    plan.inverse(ys, out);
    return out;
}

/// 两列数的卷积，长 xs.len + ks.len - 1：混响、滤波、多项式相乘
@also_called("convolution", "fftconvolve", "conv")
pub fn convolve(a: mem.Allocator, xs: []const $T, ks: []const T) []T {
    if (xs.len == 0 or ks.len == 0) return mem.alloc(a, T, 0);
    const out = mem.alloc(a, T, xs.len + ks.len - 1);
    if (#min(xs.len, ks.len) <= 32) { // 短的直接乘
        for *y in out { y.* = 0; }
        for x, i in xs, [0..) { for k, j in ks, [0..) { out[i + j] += x * k; } }
        return out;
    }
    var n: usize = 1;
    while (n < out.len) n *= 2;
    const both = mem.alloc(a, Complex(T), n); // 两列实数当一个复数的实部、虚部：平方的虚部是两倍的乘积
    defer mem.free(a, both);
    for *b, i in both, [0..) {
        b.* = .{ .re = if (i < xs.len) xs[i] else 0, .im = if (i < ks.len) ks[i] else 0 };
    }
    const plan = Plan(T).init(a, n);
    defer plan.deinit();
    plan.forward(both);
    for *b in both { b.* = b.* * b.*; }
    plan.inverse(both);
    for *y, b in out, both[0..out.len] { y.* = b.im / 2; }
    return out;
}

/// 窗：切一段出来之前两头压下去。hann 平常用；blackman 漏得更少、峰宽一些；flat 不压
pub const Window = enum {
    flat, hann, hamming, blackman,

    /// n 个里第 i 个乘多少（一圈一圈接着切的那种：周期是 n）
    pub fn at(self: Window, i: usize, n: usize) f64 {
        const g = 2 * math.pi * i as f64 / n as f64;
        return switch (self) {
            .flat => 1,
            .hann => 0.5 - 0.5 * #cos(g as f64),
            .hamming => 0.54 - 0.46 * #cos(g as f64),
            .blackman => 0.42 - 0.5 * #cos(g as f64) + 0.08 * #cos((2 * g) as f64)
        };
    }

    pub fn apply(self: Window, xs: []$T) void {
        for *x, i in xs, [0..) { x.* *= self.at(i, xs.len) as T; }
    }

    /// 一张 n 个的表：一样长的一段段都要加窗时先算好，`x * w` 就行（apply 每次重算余弦）
    @also_called("make", "values", "coefficients", "get_window", "samples")
    pub fn table(self: Window, T: type, a: mem.Allocator, n: usize) []T {
        const out = mem.alloc(a, T, n);
        for *x, i in out, [0..) { x.* = self.at(i, n) as T; }
        return out;
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

// 照定义算的，n²
fn slow(T: type, a: mem.Allocator, xs: []const Complex(T)) []Complex(T) {
    const out = mem.alloc(a, Complex(T), xs.len);
    for *y, k in out, [0..) {
        var re: f64 = 0;
        var im: f64 = 0;
        for x, t in xs, [0..) {
            const w = on_circle(f64, (k * t % xs.len) as f64 / xs.len as f64);
            re += x.re as f64 * w.re - x.im as f64 * w.im;
            im += x.re as f64 * w.im + x.im as f64 * w.re;
        }
        y.* = .{ .re = re as T, .im = im as T };
    }
    return out;
}

fn apart(xs: []const Complex($T), ys: []const Complex(T)) f64 {
    var most: f64 = 0;
    for x, y in xs, ys { most = #max(most, (x - y).abs() as f64); }
    return most;
}

fn noise(T: type, a: mem.Allocator, n: usize, seed: u64) []Complex(T) {
    var r = Random.init(seed);
    const out = mem.alloc(a, Complex(T), n);
    for *x in out { x.* = .{ .re = r.range(f64, -1, 1) as T, .im = r.range(f64, -1, 1) as T }; }
    return out;
}

test "和照定义算的一样；逆变换回得来——1 到 70 每个长度，f64 和 f32" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for n in [1 as usize .. 71) {
        const xs = noise(f64, a, n, n as u64);
        const ys = forward(a, xs);
        try #expect(apart(ys, slow(f64, a, xs)) < 1e-12 * (n + 4) as f64);
        try #expect(apart(inverse(a, ys), xs) < 1e-13 * (n + 4) as f64);
        const low = noise(f32, a, n, n as u64);
        try #expect(apart(forward(a, low), slow(f32, a, low)) < 2e-6 * (n + 4) as f64);
    }
}

test "实数的：和当复数算的前一半一样，单数长、双数长都行；逆的回得来" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for n in [_]usize{ 1, 2, 3, 4, 5, 6, 8, 9, 10, 12, 15, 16, 30, 31, 64, 100, 128, 441 } {
        const xs = mem.alloc(a, f64, n);
        const whole = mem.alloc(a, Complex(f64), n);
        var r = Random.init(n as u64 + 9);
        for *x, *w in xs, whole {
            x.* = r.range(f64, -1, 1);
            w.* = .{ .re = x.* };
        }
        const ys = forward_real(a, xs);
        try #expect(ys.len == n / 2 + 1);
        try #expect(apart(ys, slow(f64, a, whole)[0..ys.len]) < 1e-12 * (n + 4) as f64);
        for x, y in xs, inverse_real(a, ys, n) { try #expect(#abs(x - y) < 1e-13 * (n + 4) as f64); }
    }
}

test "440 赫兹的音在它那一格最响；加了窗，旁边漏得少" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const rate: f64 = 44100;
    const xs = mem.alloc(a, f32, 4096);
    for *x, i in xs, [0..) { x.* = #sin(2 * math.pi * 440 * i as f64 / rate) as f32; }
    const plain = forward_real(a, xs);
    Window.hann.apply(xs);
    const ys = forward_real(a, xs);
    var best: usize = 0;
    for y, k in ys, [0..) { if (y.abs() > ys[best].abs()) best = k; }
    try #expect(#abs(best as f64 * rate / 4096 - 440) < rate / 4096);
    try #expect(ys[best + 60].abs() / ys[best].abs() < 0.01 * plain[best + 60].abs() / plain[best].abs());
}

test "卷积：长的和直接乘的一样；空的给空的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var r = Random.init(3);
    const xs = mem.alloc(a, f64, 300);
    const ks = mem.alloc(a, f64, 77);
    for *x in xs { x.* = r.range(f64, -1, 1); }
    for *k in ks { k.* = r.range(f64, -1, 1); }
    const fast = convolve(a, xs, ks);
    try #expect(fast.len == 376);
    for y, i in fast, [0..) {
        var sum: f64 = 0;
        for k, j in ks, [0..) { if (i >= j and i - j < xs.len) sum += xs[i - j] * k; }
        try #expect(#abs(y - sum) < 1e-12);
    }
    try #expect(convolve(a, xs, xs[0..0]).len == 0);
}
