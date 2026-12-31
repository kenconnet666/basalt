// 宿主程序内部的宽整数辅助函数。复用 C ABI 转接层，Win64 的参数按地址传入，返回值走 XMM0。
// 只用 u64 除法和移位相减，不能在这里生成对这些入口自身的调用。
import .soft_int;

// i386 上 64 位整数的除法（libgcc / compiler-rt 的名字；32 位 ARM 的走 soft_aeabi 的 __aeabi_uldivmod）：不链 C 库时没有 libgcc
export fn __udivdi3(n: u64, d: u64) u64 {
    return soft_int.udivmod(u64, n, d, null);
}

export fn __umoddi3(n: u64, d: u64) u64 {
    var r: u64 = 0;
    _ = soft_int.udivmod(u64, n, d, &r);
    return r;
}

export fn __divdi3(n: i64, d: i64) i64 {
    return soft_int.sdivmod(i64, n, d, null);
}

export fn __moddi3(n: i64, d: i64) i64 {
    var r: i64 = 0;
    _ = soft_int.sdivmod(i64, n, d, &r);
    return r;
}

export fn __udivti3(n: u128, d: u128) u128 {
    return soft_int.udivmod(u128, n, d, null);
}

export fn __umodti3(n: u128, d: u128) u128 {
    var r: u128 = 0;
    _ = soft_int.udivmod(u128, n, d, &r);
    return r;
}

export fn __divti3(n: i128, d: i128) i128 {
    return soft_int.sdivmod(i128, n, d, null);
}

export fn __modti3(n: i128, d: i128) i128 {
    var r: i128 = 0;
    _ = soft_int.sdivmod(i128, n, d, &r);
    return r;
}

/// 128 位以上的除法、取余（编译器生成的调用，llvm/ops.bsl 的 divide）：n 段，低的在前
export fn bs_divmod_wide(q: [*]u64, r: [*]u64, num: [*]const u64, den: [*]const u64, n: usize) void {
    if (comptime #bits(usize) == 64) soft_int.divmod_limbs(q, r, num, den, n) else #trap();
}

// ---------------------------------------------------------------- 128 位整数和浮点互转（LLVM 把 i128 的 sitofp、fptosi 这些变成调这几个）
// 只用 u64 和浮点互转、移位：整数转浮点先右移 s 位成 64 位、移出去的不是 0 就在最低位记 1（粘滞位：只舍入一次），转完乘 2^s（准的）；
// 浮点转整数按位拆出尾数和指数再移位，越界的饱和（同 as 的语义，NaN 是 0）

fn pow2(s: u32) f64 {
    return #bit_cast(f64, ((1023 + s) as u64) << 52);
}

// 64 位的这一步单独一个、不内联：优化器看得出高 64 位是 0，会并回“i128 转浮点”——正是在写的这几个，自己调自己
//（i128 是合法类型的 s390x 上就是，2026-12-28）
@inline(.never)
fn u64_to(F: type, x: u64) F { return x as F; }

@inline(.never)
fn to_u64(a: f64) u64 { return a as u64; }

fn u128_to(F: type, x: u128) F {
    const hi = #trunc(u64, x >> 64);
    if (hi == 0) return u64_to(F, #trunc(u64, x));
    const s = 64 - #clz(hi); // 1…64
    const lost = x << ((128 - s) as u7);
    const v = #trunc(u64, x >> (s as u7)) | (if (lost != 0) 1 as u64 else 0);
    return u64_to(F, v) * (pow2(s) as F);
}

fn i128_to(F: type, x: i128) F {
    if (x >= 0) return u128_to(F, x as u128);
    const r = u128_to(F, ~#bit_cast(u128, x) +% 1); // 绝对值（最小值的也对：2^127）
    return -r;
}

// a 的整数部分（向 0 截断），超过 2^128 的饱和到最大，负数和 NaN 给 0
fn to_u128(a: f64) u128 {
    if (!(a >= 1.0)) return 0;
    if (a < 18446744073709551616.0) return to_u64(a) as u128;
    const bits = #bit_cast(u64, a);
    const e = ((bits >> 52) & 0x7ff) as u32; // a = m * 2^(e - 1075)，m 是 53 位
    if (e >= 1075 + 76) return ~(0 as u128); // 不小于 2^128（含无穷）
    const m = (bits & ((1 << 52) - 1)) | (1 << 52);
    return (m as u128) << ((e - 1075) as u7);
}

fn to_i128(a: f64) i128 {
    if (a >= 0) {
        const u = to_u128(a);
        return if (u >> 127 != 0) #bit_cast(i128, ~((1 as u128) << 127)) else u as i128;
    }
    const u = to_u128(-a);
    return if (u > (1 << 127)) #bit_cast(i128, (1 as u128) << 127) else #bit_cast(i128, ~u +% 1);
}

export fn __floatuntidf(a: u128) f64 {
    return u128_to(f64, a);
}

export fn __floatuntisf(a: u128) f32 {
    return u128_to(f32, a);
}

export fn __floattidf(a: i128) f64 {
    return i128_to(f64, a);
}

export fn __floattisf(a: i128) f32 {
    return i128_to(f32, a);
}

export fn __fixunsdfti(a: f64) u128 {
    return to_u128(a);
}

export fn __fixunssfti(a: f32) u128 {
    return to_u128(a as f64);
}

export fn __fixdfti(a: f64) i128 {
    return to_i128(a);
}

export fn __fixsfti(a: f32) i128 {
    return to_i128(a as f64);
}
