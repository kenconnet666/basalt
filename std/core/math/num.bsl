//*
数的方法（syntax.md 第 8 节；2026-12-13 方法写法盘点时加的，自己定的）：整数、浮点、十进制（d64……）的值上写 x.名字(…) 就是调这里的 名字(x, …)，
同字符串、切片的方法（std.core.text.str、std.core.collections.slice），只来自 std 固定的模块，用户不能加。

    const v = speed.clamp(0, 10);       // #min(#max(speed, 0), 10)
    const d = (a - b).abs();
    const m = t.lerp(1.0, 0.5);         // 浮点的
    const off = size.next_multiple_of(16);   // 往上取到 16 的倍数（无符号整数）
*//

import .decimal;

// 夹在 [lo, hi] 里。这几个（clamp、abs、min、max）也收向量，逐个分量做
pub fn clamp(x: $T, lo: T, hi: T) T {
    per_lane(T);
    return #min(#max(x, lo), hi);
}

@also_called("unsigned_abs", "fabs", "absolute")
pub fn abs(x: $T) T {
    per_lane(T);
    return #abs(x);
}

pub fn min(x: $T, y: T) T {
    per_lane(T);
    return #min(x, y);
}

pub fn max(x: $T, y: T) T {
    per_lane(T);
    return #max(x, y);
}

/// 类型 T 装得下的最大的数：`num.max_of(u8)` 是 255；浮点是最大的有限数，`num.max_of(f64)` 是 1.7976931348623157e+308（无穷大写 math.inf）
@also_called("max_int", "max_value", "int_max", "limits", "max_float", "float_max", "dbl_max", "flt_max", "largest")
pub fn max_of(T: type) T {
    if (#type_kind(T) == .float) return below_inf(T);
    integer(T);
    const all = ~(0 as #Int(.unsigned, #bits(T)));
    return if (comptime #is_signed(T)) (all >> 1) as T else all as T;
}

/// 最小的：`num.min_of(i8)` 是 -128，无符号的是 0；浮点是负的那头，`-max_of(T)`（不是最接近零的那个）
@also_called("min_int", "min_value", "int_min", "lowest")
pub fn min_of(T: type) T {
    if (#type_kind(T) == .float) return -below_inf(T);
    integer(T);
    return if (comptime #is_signed(T)) -max_of(T) - 1 else 0;
}

/// 浮点类型 T 里比 1 大的头一个数比 1 大多少：`num.epsilon(f64)` 是 2.220446049250313e-16。
/// 比两个算出来的数时拿它乘上数的大小当容许的差
@also_called("eps", "machine_epsilon", "float_epsilon", "dbl_epsilon", "flt_epsilon", "ulp")
pub fn epsilon(T: type) T {
    if (#type_kind(T) != .float) #compile_error($"num.epsilon takes a float type, not {#type_name(T)}");
    const one: T = 1;
    return #bit_cast(T, #bit_cast(#Int(.unsigned, #bits(T)), one) + 1) - one;
}

// 无穷大前面的那个数。f80 的整数位是存着的，往下一格要跳过它
fn below_inf(T: type) T {
    if (T == f80) return #bit_cast(f80, 0x7ffe_ffff_ffff_ffff_ffff as u80);
    const fraction: u32 = switch (T) { f16 => 10, bf16 => 7, f32 => 23, f64 => 52, else => 112 }; // 存的尾数几位
    const U = #Int(.unsigned, #bits(T));
    return #bit_cast(T, ~(0 as U) >> 1 ^ (1 as U) << fraction); // 指数只差最低一位没满，尾数全是 1
}

/// 换成整数，装不下的停在它的两头：`(300 as i32).saturate(u8)` 是 255，`(-5 as i32).saturate(u8)` 是 0。
/// 小数也收：去掉小数部分，太大太小的停在两头，NaN 是 0（`(1e10 as f64).saturate(i32)`）。
/// 和 `x as T` 差在：那是说“一定装得下”，调试档装不下就停；`#trunc(T, x)` 是回绕
@also_called("saturating_cast", "saturate_cast", "lossy_cast", "clamp_cast", "sat_cast")
pub fn saturate(x: $S, T: type) T {
    integer(T);
    if (comptime #type_kind(S) == .float) {
        if (x != x) return 0;
        if (x >= past(S, T)) return max_of(T);
        if (x <= min_of(T) as S) return min_of(T);
        return x as T;
    }
    integer(S);
    const bits = comptime #max(#bits(S), #bits(T)); // 两边都装得下的宽度里比
    if (comptime #is_signed(S)) {
        if (x < 0) {
            if (comptime #is_signed(T)) {
                const W = #Int(.signed, bits);
                return if ((x as W) < (min_of(T) as W)) min_of(T) else x as T;
            } else {
                return 0;
            }
        }
    }
    const W = #Int(.unsigned, bits);
    return if ((x as W) > (max_of(T) as W)) max_of(T) else x as T;
}

// T 装得下的最大的数再加一，写成浮点 S：总是 2 的幂，精确。max_of(T) 写成浮点常常往上舍一格，拿它比会放过一个装不下的
fn past(S: type, T: type) S {
    const n = comptime #bits(T) - (if (#is_signed(T)) 1 else 0);
    return comptime (((1 as #Int(.unsigned, n + 1)) << n) as S);
}

/// x 放得进 T 就是它，放不下是 null：外面来的数（文件里的长度、脚本给的编号）收窄以前先问。放不下就是程序错了的写 `x as T`（调试档停下），
/// 要封顶的写 saturate。小数得正好是整数才算放得进（2.5、NaN、太大的都是 null）；要去掉小数部分的先 `#trunc(x)`
/// T 是枚举时：有哪个成员是这个值就给它，没有是 null（读文件、收网络包里的种类；`x as Kind` 对来路不明的数不查）
@also_called(
    "try_from", "try_into", "try_cast", "cast", "in_range", "int_cast", "narrow", "as_checked", "int_to_enum",
    "enum_from_int", "to_enum", "from_int"
)
pub fn checked_cast(x: $S, T: type) ?T {
    if (comptime #type_kind(T) == .decimal) { // 十进制：小数照它的位数舍入，整数部分装不下的（和 NaN、无穷）是 null
        return switch (comptime #type_kind(S)) {
            .float => decimal.checked_from_f64(T, x as f64),
            .decimal => decimal.checked_resize(T, x),
            else => decimal.checked_from_int(T, x),
        };
    }
    if (comptime #type_kind(S) == .decimal) {
        integer(T);
        return if (decimal.round_to(x, 0) == x) decimal.checked_to_int(T, x) else null;
    }
    if (comptime #type_kind(S) == .float) {
        integer(T);
        if (x != #trunc(x) or x >= past(S, T) or x < min_of(T) as S) return null; // NaN 和自己不等，在第一条里
        return x as T;
    }
    integer(S);
    if (#type_kind(T) == .enum_) {
        for m in #fields(T) { if (x as i128 == m.value as i128) return m.value as T; }
        return null;
    }
    integer(T);
    const bits = comptime #max(#bits(S), #bits(T)); // 两边都装得下的宽度里比（同 saturate）
    if (comptime #is_signed(S)) {
        if (x < 0) {
            if (comptime #is_signed(T)) {
                const W = #Int(.signed, bits);
                return if ((x as W) < (min_of(T) as W)) null else x as T;
            } else {
                return null;
            }
        }
    }
    const W = #Int(.unsigned, bits);
    return if ((x as W) > (max_of(T) as W)) null else x as T;
}

/// x / by；除不了的是 null：by 是 0、最小的负数除以 -1（装不下），十进制的商装不下。加、减、乘的是内建 #checked_add / sub / mul
@also_called("try_div", "div_checked", "safe_div")
pub fn checked_div(x: $T, by: T) ?T {
    if (comptime #type_kind(T) == .decimal) {
        return decimal.checked_div(x, by);
    } else {
        integer(T);
        if (by == 0) return null;
        if (comptime #is_signed(T)) { if (by == -1 and x == min_of(T)) return null; }
        return x / by;
    }
}

// -1、0、1（无符号的只有 0、1；浮点的 NaN 给 NaN 本身）
@also_called("signum", "sgn")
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

// 四舍五入到小数点后 digits 位，正好一半的远离 0（同 #round）；digits 是负的往左数：-2 是到百位。
// 十进制的是精确的；浮点的先乘再取整，2.675 这种存不准的按存下来的值算
pub fn round_to(x: $T, digits: i32) T {
    if (comptime decimal.is_decimal(T)) return decimal.round_to(x, digits);
    float(T);
    var by: T = 1;
    for _ in [0..#abs(digits)) { by *= 10; }
    return if (digits >= 0) #round(x * by) / by else #round(x / by) * by;
}

/// 十进制往下取到小数点后 digits 位（负的往左数）：1.239 到两位是 1.23，-1.231 是 -1.24。扣税、分账这些要单向取整的地方
@also_called("round_down", "floor_digits", "quantize")
pub fn floor_to(x: $T, digits: i32) T {
    only_decimal(T);
    return decimal.toward(x, digits, false);
}

/// 十进制往上取到小数点后 digits 位：1.231 到两位是 1.24
@also_called("round_up", "ceil_digits")
pub fn ceil_to(x: $T, digits: i32) T {
    only_decimal(T);
    return decimal.toward(x, digits, true);
}

// 浮点的 1.15 存下来比 1.15 小一点，往下取会少一分：不给，要就自己写
fn only_decimal(T: type) void {
    if (comptime !decimal.is_decimal(T))
        #compile_error("'floor_to' and 'ceil_to' are for decimals (d64, d128): a float's 1.15 is stored a little under 1.15, and rounding one way loses a digit; '#floor(x * 100) / 100' takes it as it is");
}

/// 两个数差多少，不管谁大：无符号的不会绕回去（3 和 9 是 6），有符号的给同样宽的无符号数（-100 和 100 的 i8 是 200）；
/// 小数、向量也行
@also_called("absdiff", "abs_sub", "abs_delta", "diff_abs")
pub fn abs_diff(a: $T, b: T) Gap(T) {
    if (comptime #type_kind(T) == .int) return #bit_cast(Gap(T), if (a > b) a -% b else b -% a);
    per_lane(T);
    return #max(a, b) - #min(a, b);
}

fn Gap(T: type) type { return if (#type_kind(T) == .int) #Int(.unsigned, #bits(T)) else T; }

// a 到 b 之间按 t 插值（浮点）
pub fn lerp(a: $T, b: T, t: T) T {
    float(T);
    return a + (b - a) * t;
}

/// 取余，落在 [0, by) 里（by 是正的），负的数从另一头绕回来（a % b 是照 a 的正负）——角度、循环的时间、环形的坐标。整数也行
@also_called("modulo", "mod", "rem_euclid", "mod_euclid", "floor_mod", "pos_mod")
pub fn wrap(x: $T, by: T) T {
    if (comptime #type_kind(T) == .int) {
        const r = x % by;
        return if (r < 0) r + by else r;
    }
    float(T);
    const r = x - #floor(x / by) * by;
    return if (r >= by) 0 else r; // 很小的负数加上 by 会舍入成 by 本身
}

/// 同 wrap，落在 [-by/2, by/2) 里：两个角度差多少、往哪边转近——(want - now).wrap_signed(360)
@also_called("angle_diff", "wrap_angle", "delta_angle", "wrap_centered", "shortest_angle")
pub fn wrap_signed(x: $T, by: T) T {
    return wrap(x + by / 2, by) - by / 2;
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

@also_called("rotl", "rol", "rotate_l")
pub fn rotate_left(x: $T, n: u32) T {
    return #rotl(x, n);
}

@also_called("rotr", "ror")
pub fn rotate_right(x: $T, n: u32) T {
    return #rotr(x, n);
}

@also_called("popcount", "pop_count", "popcnt", "bit_count", "count_bits", "hamming_weight")
pub fn count_ones(x: $T) u32 {
    return #pop_count(x);
}

@also_called("clz", "nlz", "lzcnt", "countl_zero", "number_of_leading_zeros")
pub fn leading_zeros(x: $T) u32 {
    return #clz(x);
}

@also_called("ctz", "ntz", "tzcnt", "countr_zero", "number_of_trailing_zeros")
pub fn trailing_zeros(x: $T) u32 {
    return #ctz(x);
}

/// 写成二进制要几位：0 是 0，1 是 1，255 是 8，256 是 9。只收无符号的
@also_called("bit_width", "num_bits", "bits_len", "significant_bits")
pub fn bit_length(x: $T) u32 {
    unsigned(T);
    return #bits(T) as u32 - #clz(x) as u32;
}

/// 以 2 为底的对数，去掉小数：1 是 0，255 是 7，256 是 8。只收无符号的，0 没有对数、是程序错了（调试档停下）
@also_called("log2_int", "floor_log2", "log2i", "highest_bit", "msb")
pub fn ilog2(x: $T) u32 {
    unsigned(T);
    return bit_length(x) - 1;
}

/// 正好是 2 的几次方（0 不是）。只收无符号的
@also_called("is_pow2", "is_pow_of_two", "is_power_of_2", "has_single_bit", "ispow2")
pub fn is_power_of_two(x: $T) bool {
    unsigned(T);
    return x != 0 and x & (x - 1) == 0;
}

/// 不小于 x 的最小的 2 的幂：5 是 8，8 是 8，0 是 1。大到 T 放不下是程序错了（调试档停下）
@also_called("ceil_power_of_two", "ceil_pow2", "bit_ceil", "round_up_to_power_of_two", "next_pow2")
pub fn next_power_of_two(x: $T) T {
    unsigned(T);
    if (x <= 1) return 1;
    return 1 as T << (#bits(T) - #clz(x - 1)) as u32;
}

@also_called("bit_reverse", "bitreverse")
pub fn reverse_bits(x: $T) T {
    return #bit_reverse(x);
}

@also_called("byte_swap", "bswap", "byteswap", "reverse_bytes")
pub fn swap_bytes(x: $T) T {
    return #byte_swap(x);
}

fn integer(T: type) void {
    if (#type_kind(T) != .int) #compile_error("this method takes an integer");
}

fn numeric(T: type) void {
    if (comptime (#type_kind(T) != .int and #type_kind(T) != .float and !decimal.is_decimal(T)))
        #compile_error("number methods take an integer, a float or a decimal");
}

fn per_lane(T: type) void {
    if (#type_kind(T) != .vector) numeric(T);
}

fn unsigned(T: type) void {
    if (#type_kind(T) != .int or #is_signed(T)) #compile_error("this method takes an unsigned integer");
}

fn float(T: type) void {
    if (#type_kind(T) != .float) #compile_error("this method takes a float");
}

test "max_of / min_of / epsilon：浮点的是最大的有限数、负的那头、1 后面那一格，和 C 的 DBL_MAX、FLT_EPSILON 一样" {
    try #expect(max_of(f64) == 1.7976931348623157e308 and min_of(f64) == -1.7976931348623157e308);
    try #expect(max_of(f32) == 3.4028234663852886e38 and max_of(f16) == 65504 and max_of(bf16) > 3.38e38 as bf16);
    try #expect(epsilon(f64) == 2.220446049250313e-16
        and epsilon(f32) == 1.1920929e-7
        and epsilon(f16) == 0.0009765625);
    const top = comptime max_of(f32); // 编译期也能算
    try #expect(top as f64 * 2 > top as f64 and top * 2 > top and !(top * 2).is_finite());
    try #expect(1 + epsilon(f64) != 1 and 1 + epsilon(f64) / 2 == 1);
}

test "整数的两头；饱和转换：往小的、换符号、往大的" {
    try #expect(max_of(u8) == 255 and min_of(u8) == 0 and max_of(i8) == 127 and min_of(i8) == -128);
    try #expect(max_of(i64) == 0x7fff_ffff_ffff_ffff
        and min_of(i128) == -max_of(i128) - 1
        and max_of(u128) == ~(0 as u128));
    try #expect((300 as i32).saturate(u8) == 255 and (-5 as i32).saturate(u8) == 0 and (77 as i32).saturate(u8) == 77);
    try #expect((-300 as i32).saturate(i8) == -128
        and (200 as u8).saturate(i8) == 127
        and (-1 as i8).saturate(u64) == 0);
    try #expect((max_of(u64)).saturate(i64) == max_of(i64) and (min_of(i64)).saturate(i128) == min_of(i64) as i128);
    try #expect((max_of(u128)).saturate(u32) == max_of(u32) and (5 as u8).saturate(i128) == 5);
}

test "整除方向、精确商和边界" {
    const x: i32 = -7;
    try #expect(x.div_floor(3) == -3 and x.div_ceil(3) == -2 and x.div_trunc(3) == -2);
    try #expect(x.div_ceil(-3) == 3 and x.div_floor(-3) == 2 and (7 as i32).div_floor(-3) == -3);
    try #expect(x.div_exact(3) == null and x.div_exact(0) == null and x.div_exact(-1).! == 7);
    const low: i8 = -128;
    try #expect(low.div_exact(-1) == null and low.div_exact(2).! == -64);
    const top: u64 = 0xffffffffffffffff;
    try #expect(top.div_ceil(2) == 0x8000000000000000 and top.div_floor(2) == top / 2);
    try #expect(top.is_multiple_of(3) and !top.is_multiple_of(2) and top.div_ceil(top) == 1);
}

test "数的方法：掩码、检查算术、旋转和位计数" {
    const x: u8 = 0x81;
    try #expect(x.has_all(0) and !x.has_any(0) and x.has_all(0x81) and x.has_any(3) and !x.has_all(3));
    try #expect(x.checked_add(127) == null and x.checked_sub(130) == null and x.checked_mul(2) == null);
    try #expect(x.checked_add(1).! == 130 and x.checked_sub(1).! == 128 and x.checked_mul(1).! == x);
    try #expect(x.rotate_left(9) == 3 and x.rotate_right(1) == 0xc0 and x.count_ones() == 2);
    try #expect((0 as u8).leading_zeros() == 8 and (8 as u16).trailing_zeros() == 3);
    try #expect((1 as u8).reverse_bits() == 128 and (0xff00 as u16).swap_bytes() == 255);
}

test "数的方法：十进制也能用；保留几位小数" {
    const d: d128 = -2.345;
    try #expect(d.abs() == 2.345 and d.sign() == -1 and d.min(1) == d and d.clamp(-1, 1) == -1);
    try #expect(d.round_to(2) == -2.35
        and d.round_to(5) == d
        and d.round_to(0) == -2
        and (1250 as d64).round_to(-2) == 1300);
    try #expect((49 as d64).round_to(-2) == 0 and (50 as d64).round_to(-2) == 100 and (5 as d64).round_to(-9) == 0);
    try #expect((2.5 as f64).round_to(0) == 3
        and (-1.25 as f64).round_to(1) == -1.3
        and (1234.0 as f32).round_to(-2) == 1200);
}

test "十进制单向取整：按数轴的方向，正好的不动，比一个单位还小的也对" {
    const x: d128 = 1.231;
    try #expect(x.floor_to(2) == 1.23
        and x.ceil_to(2) == 1.24
        and (0 - x).floor_to(2) == -1.24
        and (0 - x).ceil_to(2) == -1.23);
    try #expect((1.20 as d64).ceil_to(1) == 1.2
        and (1.2 as d64).floor_to(5) == 1.2
        and (1250 as d64).ceil_to(-2) == 1300);
    try #expect((0.0001 as d64).ceil_to(2) == 0.01
        and (0.0001 as d64).floor_to(2) == 0
        and (-0.0001 as d64).floor_to(0) == -1);
    try #expect((3 as d64).ceil_to(-1) == 10
        and (0 as d128).ceil_to(-3) == 0
        and (12345678901234.56 as d64).floor_to(0) == 12345678901234);
    // 随手几百个：夹在中间、差不到一个单位、都是 0.01 的倍数
    for i in [0 as i64 .. 300) {
        const v = (i * 7919 % 100003 - 50000) as d128 / 1000;
        const lo = v.floor_to(2);
        const hi = v.ceil_to(2);
        try #expect(lo <= v
            and v <= hi
            and hi - lo == (if (lo == v) 0 else 0.01)
            and lo.round_to(2) == lo
            and hi.round_to(2) == hi);
    }
}

test "数的方法：next_multiple_of" {
    const x: u64 = 17;
    try #expect(x.next_multiple_of(8) == 24
        and (24 as u64).next_multiple_of(8) == 24
        and (0 as u32).next_multiple_of(4) == 0);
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

test "2 的幂：是不是、往上取到哪；要几位、对数" {
    try #expect(is_power_of_two(1 as u32) and is_power_of_two(64 as usize) and !is_power_of_two(0 as u8));
    try #expect(!is_power_of_two(6 as u32) and (128 as u8).is_power_of_two());
    try #expect((0 as u32).next_power_of_two() == 1 and (5 as u32).next_power_of_two() == 8);
    try #expect((8 as u64).next_power_of_two() == 8 and (100 as u8).next_power_of_two() == 128);
    try #expect((0 as u8).bit_length() == 0 and (255 as u8).bit_length() == 8 and (256 as u64).bit_length() == 9);
    try #expect((1 as u32).ilog2() == 0 and (255 as u16).ilog2() == 7 and ((1 as u64) << 63).ilog2() == 63);
}

test "小数换整数：saturate 停在两头、NaN 是 0；checked_cast 只收正好是整数、装得下的" {
    try #expect((1e10 as f64).saturate(i32) == max_of(i32) and (-1e10 as f64).saturate(i32) == min_of(i32));
    try #expect((2.9 as f32).saturate(u8) == 2 and (-0.5 as f32).saturate(u8) == 0 and (-3.0 as f64).saturate(u8) == 0);
    try #expect(((0.0 as f64) / 0.0).saturate(i64) == 0 and ((1.0 as f32) / 0.0).saturate(u64) == max_of(u64));
    try #expect((2147483647.0 as f64).saturate(i32) == max_of(i32)
        and (2147483648.0 as f32).saturate(i32) == max_of(i32));
    try #expect((9223372036854775808.0 as f64).saturate(i64) == max_of(i64)
        and (60000.0 as f16).saturate(i32) == 60000);
    try #expect((255.0 as f64).saturate(u8) == 255
        and (255.9 as f64).saturate(u8) == 255
        and (256.0 as f64).saturate(u8) == 255);
    try #expect(checked_cast(3.0 as f64, i32).! == 3 and checked_cast(-128.0 as f32, i8).! == -128);
    try #expect(checked_cast(2.5 as f64, i32) == null and checked_cast((0.0 as f64) / 0.0, i32) == null);
    try #expect(checked_cast(128.0 as f32, i8) == null and checked_cast(-1.0 as f64, u32) == null);
    try #expect(checked_cast(9223372036854775808.0 as f64, i64) == null
        and checked_cast((1.0 as f64) / 0.0, u128) == null);
    try #expect(checked_cast(#trunc(-7.9 as f64), i32).! == -7
        and checked_cast(18446744073709549568.0 as f64, u64) != null);
}

test "checked_cast 和十进制：装不下的、不是整数的是 null；checked_div：除以 0、装不下的是 null" {
    try #expect((1.5 as f64).checked_cast(d64) == 1.5 as d64 and (1e300 as f64).checked_cast(d64) == null);
    try #expect((7 as u8).checked_cast(d128) == 7 as d128 and (99999999999999999999 as i128).checked_cast(d64) == null);
    try #expect((3 as d64).checked_cast(u8) == 3
        and (3.5 as d64).checked_cast(u8) == null
        and (300 as d64).checked_cast(u8) == null);
    try #expect((7 as i32).checked_div(2) == 3 and (7 as u8).checked_div(0) == null);
    try #expect((-128 as i8).checked_div(-1) == null and (1 as d64).checked_div(4) == 0.25 as d64);
}

test "checked_cast：放得下给数、放不下是 null，正负、宽窄、64 位的两头" {
    try #expect(checked_cast(200 as i64, u8).! == 200 and checked_cast(256 as i64, u8) == null);
    try #expect(checked_cast(-1 as i32, u32) == null and checked_cast(-128 as i32, i8).! == -128);
    try #expect(checked_cast(max_of(u64), i64) == null and checked_cast(max_of(i64), u64).! == max_of(i64) as u64);
    try #expect(checked_cast(7 as u8, i64).! == 7 and checked_cast(min_of(i64), i32) == null);
    const Section = enum(u8) { types = 1, code = 10, far = 200 };
    try #expect(checked_cast(10 as u64, Section) == Section.code and checked_cast(200 as i32, Section) == Section.far);
    try #expect(checked_cast(2 as u8, Section) == null and checked_cast(-1 as i32, Section) == null);
    try #expect(checked_cast(266 as u32, Section) == null); // 低 8 位正好是 10 的不算
}

test "#fma 只舍一次：没有这条指令的目标（网页、x86-64 基线、Cortex-M0）上软件算的也是" {
    const one: f32 = #black_box(1 + 1.0 / 4096);
    const near: f64 = #black_box(1 + 1.0 / 1073741824);
    try #expect(#fma(one, -one, 1) == -(1.0 / 2048 + 1.0 / 16777216));
    try #expect(#fma(near, -near, 1) == -(1.0 / 536870912 + 1.0 / 1152921504606846976));
    const v: #Vector(4, f32) = #splat(one);
    try #expect(#reduce_and(#fma(v, -v, #splat(1)) == #splat(-(1.0 / 2048 + 1.0 / 16777216))));
}

test "abs_diff：两头的都不溢出，哪个在前都一样；小数、向量也行" {
    try #expect((3 as u8).abs_diff(9) == 6 and (9 as u8).abs_diff(3) == 6);
    try #expect((-128 as i8).abs_diff(127) == 255 and #TypeOf((1 as i8).abs_diff(2)) == u8);
    try #expect((1.5 as f64).abs_diff(4) == 2.5);
    const a: #Vector(4, u8) = .{ 1, 200, 7, 0 };
    try #expect(#reduce_and(abs_diff(a, .{ 4, 100, 7, 255 }) == #Vector(4, u8){ 3, 100, 0, 255 }));
}
