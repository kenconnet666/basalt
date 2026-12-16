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

// 整除取整方向显式，按商和余数调整，避免 x + d - 1 溢出。除零、最小值除 -1 同 / 和 %。
pub fn div_ceil(x: $T, d: T) T {
    integer(T);
    const q = x / d;
    if (x % d == 0) return q;
    if (#is_signed(T) and ((x < 0) != (d < 0))) return q;
    return q + 1;
}

pub fn div_floor(x: $T, d: T) T {
    integer(T);
    const q = x / d;
    if (#is_signed(T) and ((x < 0) != (d < 0)) and x % d != 0) return q - 1;
    return q;
}

pub fn div_trunc(x: $T, d: T) T {
    integer(T);
    return x / d;
}

// 无精确可表示的商时返回 null，包含除以零和有符号最小值除以 -1。
pub fn div_exact(x: $T, d: T) ?T {
    integer(T);
    if (d == 0 or x % d != 0) return null;
    const q = x / d;
    if (#is_signed(T) and d == -1 and x < 0 and q < 0) return null;
    return q;
}

pub fn is_multiple_of(x: $T, d: T) bool {
    integer(T);
    return x % d == 0;
}

// 标志和整数位掩码。空集与任何集合都无交集，且为任何集合的子集。
pub fn has_any(x: $T, mask: T) bool {
    if (#type_kind(T) == .enum_) {
        const empty: T = .{};
        return (x & mask) != empty;
    }
    return (x & mask) != 0;
}

pub fn has_all(x: $T, mask: T) bool {
    return (x & mask) == mask;
}

pub fn checked_add(x: $T, y: T) ?T {
    return #checked_add(x, y);
}

pub fn checked_sub(x: $T, y: T) ?T {
    return #checked_sub(x, y);
}

pub fn checked_mul(x: $T, y: T) ?T {
    return #checked_mul(x, y);
}

pub fn rotate_left(x: $T, n: u32) T {
    return #rotl(x, n);
}

pub fn rotate_right(x: $T, n: u32) T {
    return #rotr(x, n);
}

pub fn count_ones(x: $T) u32 {
    return #pop_count(x);
}

pub fn leading_zeros(x: $T) u32 {
    return #clz(x);
}

pub fn trailing_zeros(x: $T) u32 {
    return #ctz(x);
}

pub fn reverse_bits(x: $T) T {
    return #bit_reverse(x);
}

pub fn swap_bytes(x: $T) T {
    return #byte_swap(x);
}

fn integer(T: type) void {
    if (#type_kind(T) != .int) #compile_error("this method takes an integer");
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

test "整除方向、精确商和边界" {
    const x: i32 = -7;
    #expect(x.div_floor(3) == -3 and x.div_ceil(3) == -2 and x.div_trunc(3) == -2) catch |err| return err;
    #expect(x.div_ceil(-3) == 3 and x.div_floor(-3) == 2 and (7 as i32).div_floor(-3) == -3) catch |err| return err;
    #expect(x.div_exact(3) == null and x.div_exact(0) == null and x.div_exact(-1).? == 7) catch |err| return err;
    const low: i8 = -128;
    #expect(low.div_exact(-1) == null and low.div_exact(2).? == -64) catch |err| return err;
    const top: u64 = 0xffffffffffffffff;
    #expect(top.div_ceil(2) == 0x8000000000000000 and top.div_floor(2) == top / 2) catch |err| return err;
    #expect(top.is_multiple_of(3) and !top.is_multiple_of(2) and top.div_ceil(top) == 1) catch |err| return err;
}

test "数的方法：掩码、检查算术、旋转和位计数" {
    const x: u8 = 0x81;
    #expect(x.has_all(0) and !x.has_any(0) and x.has_all(0x81) and x.has_any(3) and !x.has_all(3)) catch |err| return err;
    #expect(x.checked_add(127) == null and x.checked_sub(130) == null and x.checked_mul(2) == null) catch |err| return err;
    #expect(x.checked_add(1).? == 130 and x.checked_sub(1).? == 128 and x.checked_mul(1).? == x) catch |err| return err;
    #expect(x.rotate_left(9) == 3 and x.rotate_right(1) == 0xc0 and x.count_ones() == 2) catch |err| return err;
    #expect((0 as u8).leading_zeros() == 8 and (8 as u16).trailing_zeros() == 3) catch |err| return err;
    #expect((1 as u8).reverse_bits() == 128 and (0xff00 as u16).swap_bytes() == 255) catch |err| return err;
}

test "数的方法：next_multiple_of" {
    const x: u64 = 17;
    #expect(x.next_multiple_of(8) == 24 and (24 as u64).next_multiple_of(8) == 24 and (0 as u32).next_multiple_of(4) == 0) catch |err| return err;
    const big: u8 = 250;
    #expect(big.next_multiple_of(5) == 250 and (3 as usize).next_multiple_of(10) == 10) catch |err| return err;
}

test "数的方法：clamp / abs / min / max / sign / lerp / is_nan / is_finite" {
    const x: i32 = -7;
    #expect(x.clamp(-5, 5) == -5 and x.abs() == 7 and x.sign() == -1 and x.max(3) == 3 and x.min(3) == -7) catch |err| return err;
    const u: u8 = 200;
    #expect(u.clamp(0, 100) == 100 and u.sign() == 1) catch |err| return err;
    const f: f64 = 0.25;
    #expect(f.lerp(1.0, 0.5) == 0.625 and (-f).abs() == 0.25 and (-f).sign() == -1.0) catch |err| return err;
    const zero: f64 = 0.0;
    const n = zero / zero;
    #expect(n.is_nan() and !n.is_finite() and f.is_finite()) catch |err| return err;
}
