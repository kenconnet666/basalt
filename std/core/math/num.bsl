//*
数的方法（syntax.md 第 8 节；2026-12-13 方法写法盘点时加的，自己定的）：整数、浮点的值上写 x.名字(…) 就是调这里的 名字(x, …)，
同字符串、切片的方法（std.core.text.str、std.core.collections.slice），只来自 std 固定的模块，用户不能加。

    const v = speed.clamp(0, 10);       // #min(#max(speed, 0), 10)
    const d = (a - b).abs();
    const m = t.lerp(1.0, 0.5);         // 浮点的
    const off = size.next_multiple_of(16);   // 往上取到 16 的倍数（无符号整数）
*//

// 夹在 [lo, hi] 里
pub fn clamp(x: $T, lo: T, hi: T) T {
    numeric(T);
    return #min(#max(x, lo), hi);
}

pub fn abs(x: $T) T {
    numeric(T);
    return #abs(x);
}

pub fn min(x: $T, y: T) T {
    numeric(T);
    return #min(x, y);
}

pub fn max(x: $T, y: T) T {
    numeric(T);
    return #max(x, y);
}

// -1、0、1（无符号的只有 0、1；浮点的 NaN 给 NaN 本身）
pub fn sign(x: $T) T {
    numeric(T);
    if (#type_kind(T) == .float) {
        if (x != x) return x;
    }
    if (x > 0) return 1;
    if (#type_kind(T) == .int and !#is_signed(T)) { // 另一支不查：无符号的放不下 -1
        return 0;
    } else {
        return if (x < 0) -1 else 0;
    }
}

// a 到 b 之间按 t 插值（浮点）
pub fn lerp(a: $T, b: T, t: T) T {
    float(T);
    return a + (b - a) * t;
}

pub fn is_nan(x: $T) bool {
    float(T);
    return x != x;
}

// 不是无穷也不是 NaN
pub fn is_finite(x: $T) bool {
    float(T);
    return x - x == 0;
}

// 往上取到 m 的整数倍（同 Rust 的 next_multiple_of：无符号整数，m 不能是 0）：结构体的对齐、按块分配。不会在 x + m 上溢出
pub fn next_multiple_of(x: $T, m: T) T {
    unsigned(T);
    const r = x % m;
    return if (r == 0) x else x + (m - r);
}

fn numeric(T: type) void {
    if (#type_kind(T) != .int and #type_kind(T) != .float) #compile_error("number methods take an integer or a float");
}

fn unsigned(T: type) void {
    if (#type_kind(T) != .int or #is_signed(T)) #compile_error("this method takes an unsigned integer");
}

fn float(T: type) void {
    if (#type_kind(T) != .float) #compile_error("this method takes a float");
}

test "数的方法：next_multiple_of" {
    const x: u64 = 17;
    try #expect(x.next_multiple_of(8) == 24 and (24 as u64).next_multiple_of(8) == 24 and (0 as u32).next_multiple_of(4) == 0);
    const big: u8 = 250;
    try #expect(big.next_multiple_of(5) == 250 and (3 as usize).next_multiple_of(10) == 10);
}

test "数的方法：clamp / abs / min / max / sign / lerp / is_nan / is_finite" {
    const x: i32 = -7;
    try #expect(x.clamp(-5, 5) == -5 and x.abs() == 7 and x.sign() == -1 and x.max(3) == 3 and x.min(3) == -7);
    const u: u8 = 200;
    try #expect(u.clamp(0, 100) == 100 and u.sign() == 1);
    const f: f64 = 0.25;
    try #expect(f.lerp(1.0, 0.5) == 0.625 and (-f).abs() == 0.25 and (-f).sign() == -1.0);
    const zero: f64 = 0.0;
    const n = zero / zero;
    try #expect(n.is_nan() and !n.is_finite() and f.is_finite());
}
