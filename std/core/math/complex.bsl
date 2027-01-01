//*
复数 Complex(T)（std.md 第 4 节，数的类型 ④；T 是 f16 … f128，常用 f32 / f64；std.core.math 转出：math.Complex）。

    const z = math.Complex(f64){ .re = 3, .im = 4 };
    const w = z * z + 1;                      // 运算符；和 T 混着写，两边都有（2 * z）
    io.println($"{w} {z.abs()} {z.conj()} {math.Complex(f64).from_polar(1, math.pi / 2)}");   // -6+24i  5  3-4i  …

做法（自己定的）：两个字段的结构体，按值传；乘法照公式（不做 C99 附录 G 对无穷、NaN 的修正），除法用 Smith 的算法
（|c| 和 |d| 比大小再除，免得中间值溢出）；abs 是 hypot 的写法（同样防溢出）；sqrt 取实部不是负的那一支（主值）。
写出来是 a+bi / a-bi（虚部是 -0 时写 -，NaN 写 nan）。
*//

import std.core.io;
import std.core.fmt;

pub const Complex(T: type) = struct {
    re: T,
    im: T = 0,

    pub const zero = Self{ .re = 0 };
    pub const one = Self{ .re = 1 };
    pub const i = Self{ .re = 0, .im = 1 };

    /// 离原点 r、转 theta 弧度的那个；e^(iθ) 是 from_polar(1, θ)
    @also_called("polar", "cis", "rect", "expi", "from_angle", "unit")
    pub fn from_polar(r: T, theta: T) Self {
        return .{ .re = r * #cos(theta), .im = r * #sin(theta) };
    }

    // 共轭
    @also_called("conjugate")
    pub fn conj(self: Self) Self {
        return .{ .re = self.re, .im = -self.im };
    }

    // |z|：大的那个提出来再开方（不在中间值上溢出、下溢）
    @also_called("magnitude", "modulus", "length", "hypot")
    pub fn abs(self: Self) T {
        const x = #abs(self.re);
        const y = #abs(self.im);
        const big = #max(x, y);
        const small = #min(x, y);
        if (big == 0) return 0;
        const r = small / big;
        return big * #sqrt(1 + r * r);
    }

    // 辐角（-π, π]
    @also_called("phase", "angle", "theta")
    pub fn arg(self: Self) T {
        return #atan2(self.im, self.re);
    }

    // |z|^2
    @also_called("abs2", "norm_sqr", "abs_sqr", "magnitude_squared", "length_sq")
    pub fn norm(self: Self) T {
        return self.re * self.re + self.im * self.im;
    }

    pub fn exp(self: Self) Self {
        const m = #exp(self.re);
        return .{ .re = m * #cos(self.im), .im = m * #sin(self.im) };
    }

    // 主值的平方根：实部不是负的
    pub fn sqrt(self: Self) Self {
        if (self.re == 0 and self.im == 0) return .{ .re = 0, .im = self.im };
        const m = self.abs();
        const re = #sqrt((m + #abs(self.re)) / 2);
        if (self.re >= 0) return .{ .re, .im = self.im / (2 * re) };
        const im = if (self.im < 0) -re else re;
        return .{ .re = #abs(self.im) / (2 * re), .im };
    }

    // ------------------------------------------------------------ 运算符（和 T 混着写：两边都有）

    pub fn operator+(a: Self, b: Self) Self { return .{ .re = a.re + b.re, .im = a.im + b.im }; }
    pub fn operator+(a: Self, k: T) Self { return .{ .re = a.re + k, .im = a.im }; }
    pub fn operator+(k: T, a: Self) Self { return .{ .re = k + a.re, .im = a.im }; }
    pub fn operator-(a: Self, b: Self) Self { return .{ .re = a.re - b.re, .im = a.im - b.im }; }
    pub fn operator-(a: Self, k: T) Self { return .{ .re = a.re - k, .im = a.im }; }
    pub fn operator-(k: T, a: Self) Self { return .{ .re = k - a.re, .im = -a.im }; }
    pub fn operator-(a: Self) Self { return .{ .re = -a.re, .im = -a.im }; }
    pub fn operator*(a: Self, b: Self) Self {
        return .{ .re = a.re * b.re - a.im * b.im, .im = a.re * b.im + a.im * b.re };
    }
    pub fn operator*(a: Self, k: T) Self { return .{ .re = a.re * k, .im = a.im * k }; }
    pub fn operator*(k: T, a: Self) Self { return .{ .re = k * a.re, .im = k * a.im }; }
    pub fn operator/(a: Self, k: T) Self { return .{ .re = a.re / k, .im = a.im / k }; }
    pub fn operator/(k: T, a: Self) Self { return (Self{ .re = k }) / a; }

    // Smith 的算法：先按 |c| >= |d| 还是反过来分开，除以大的那个
    pub fn operator/(a: Self, b: Self) Self {
        if (#abs(b.re) >= #abs(b.im)) {
            const r = b.im / b.re;
            const den = b.re + b.im * r;
            return .{ .re = (a.re + a.im * r) / den, .im = (a.im - a.re * r) / den };
        }
        const r = b.re / b.im;
        const den = b.re * r + b.im;
        return .{ .re = (a.re * r + a.im) / den, .im = (a.im * r - a.re) / den };
    }

    pub fn operator==(a: Self, b: Self) bool { return a.re == b.re and a.im == b.im; }

    // a+bi / a-bi（实部、虚部按 T 的写法；{z:.3} 两边都按这个精度）
    pub fn format(self: Self, w: io.Writer, spec: fmt.Spec) !void {
        var plain = spec;
        plain.width = 0;
        try fmt.write_float(w, self.re, plain);
        const neg = self.im < 0 or (self.im == 0 and 1 / self.im < 0);
        if (!neg and self.im == self.im) (try w.write("+"));
        try fmt.write_float(w, self.im, plain);
        return w.write("i");
    }
};

// ---------------------------------------------------------------- 测试

const C = Complex(f64);

test "复数：四则、和实数混算、abs / arg / sqrt / exp、写法" {
    const z = C{ .re = 3, .im = 4 };
    const w = z * z + 1;
    try #expect(w == C{ .re = -6, .im = 24 } and z.abs() == 5 and z.conj() == C{ .re = 3, .im = -4 });
    try #expect((2 * z) == C{ .re = 6, .im = 8 } and (z - 3) == C{ .re = 0, .im = 4 } and -z == C{
        .re = -3,
        .im = -4
    });
    const q = (C{ .re = 1, .im = 2 }) / (C{ .re = 3, .im = 4 }); // (1+2i)/(3+4i) = 0.44+0.08i
    try #expect(#abs(q.re - 0.44) < 1e-15 and #abs(q.im - 0.08) < 1e-15);
    const s = (C{ .re = -4, .im = 0 }).sqrt();
    try #expect(s == C{ .re = 0, .im = 2 } and (C{ .re = 3, .im = 4 }).sqrt() == C{ .re = 2, .im = 1 });
    const e = (C{ .re = 0, .im = 3.141592653589793 }).exp(); // e^(iπ) = -1
    try #expect(#abs(e.re + 1) < 1e-15 and #abs(e.im) < 1e-15);
    try #expect(#abs((C{ .re = 1e300, .im = 1e300 }).abs() - 1.4142135623730951e300) < 1e285); // 不溢出
    var buf: [64]u8 = undefined;
    try #expect(fmt.buf_print(&buf, $"{z} {z.conj()} {C{ .re = 0.5 }}").! == "3+4i 3-4i 0.5+0i");
}
