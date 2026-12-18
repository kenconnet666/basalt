// 宿主程序内部的宽整数辅助函数。复用 C ABI 转接层，Win64 的参数按地址传入，返回值走 XMM0。
// 只用 u64 除法和移位相减，不能在这里生成对这些入口自身的调用。
import .soft_int;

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

// ---------------------------------------------------------------- 比 128 位宽的整数（自己的后端调）
// 值按 64 位一段的小端数组（n 段，至多 16 段即 1024 位）。只用 u64 的运算（Windows 上 u128 也走这些函数，不然自己调自己）；
// debug 档用的教科书写法：乘按段 O(n²)、除按位移减。
// shape 的低 8 位是段数 n，第 8 位是有符号，第 9、10 位是各自的选项（除法：取余；移位：0 左移、1 逻辑右移、2 算术右移）——
// 收成一个参数是为了 Windows 上 4 个参数都在寄存器里

const max_limbs = 16;

// dst = a * b 的低 n 段；返回溢出没有（有符号的按补码：积的绝对值超出范围）
export fn bs_wide_mul(dst: [*]u64, a: [*]const u64, b: [*]const u64, shape: u32) bool {
    const n = (shape & 0xff) as usize;
    const signed = shape & 0x100 != 0;
    var ua: [max_limbs]u64 = undefined;
    var ub: [max_limbs]u64 = undefined;
    for i in [0..n) {
        ua[i] = a[i];
        ub[i] = b[i];
    }
    var neg = false;
    if (signed) {
        if (ua[n - 1] >> 63 != 0) {
            negate(&ua, n);
            neg = !neg;
        }
        if (ub[n - 1] >> 63 != 0) {
            negate(&ub, n);
            neg = !neg;
        }
    }
    var full: [2 * max_limbs]u64 = undefined;
    for i in [0 .. 2 * n) { full[i] = 0; }
    for i in [0..n) {
        var carry: u64 = 0;
        for j in [0..n) { // 积 + 这一段 + 进位不超过 128 位：高半不会溢出
            var hi: u64 = 0;
            const lo = mul_64(ua[i], ub[j], &hi);
            const s1 = lo +% full[i + j];
            if (s1 < lo) hi += 1;
            const s2 = s1 +% carry;
            if (s2 < s1) hi += 1;
            full[i + j] = s2;
            carry = hi;
        }
        full[i + n] = carry;
    }
    var over = false;
    for i in [n .. 2 * n) { over = over or full[i] != 0; }
    var low: [max_limbs]u64 = undefined;
    for i in [0..n) { low[i] = full[i]; }
    if (signed) {
        // 绝对值：负的积最多 2^(64n-1)，正的最多 2^(64n-1) - 1
        if (low[n - 1] >> 63 != 0) {
            var exact_min = neg and low[n - 1] == 0x8000000000000000;
            for i in [0 .. n - 1) { exact_min = exact_min and low[i] == 0; }
            over = over or !exact_min;
        }
        if (neg) negate(&low, n);
    }
    for i in [0..n) { dst[i] = low[i]; }
    return over;
}

// dst = a / b（rem 时是 a % b）：向零取整，余数和被除数同号；有符号的 MIN / -1 回绕。b 不是 0（调用方查过）
export fn bs_wide_divmod(dst: [*]u64, a: [*]const u64, b: [*]const u64, shape: u32) void {
    const n = (shape & 0xff) as usize;
    const signed = shape & 0x100 != 0;
    const rem = shape & 0x200 != 0;
    var ua: [max_limbs]u64 = undefined;
    var ub: [max_limbs]u64 = undefined;
    for i in [0..n) {
        ua[i] = a[i];
        ub[i] = b[i];
    }
    var neg_a = false;
    var neg_b = false;
    if (signed) {
        neg_a = ua[n - 1] >> 63 != 0;
        neg_b = ub[n - 1] >> 63 != 0;
        if (neg_a) negate(&ua, n);
        if (neg_b) negate(&ub, n);
    }
    var q: [max_limbs]u64 = undefined;
    var r: [max_limbs]u64 = undefined;
    for i in [0..n) {
        q[i] = 0;
        r[i] = 0;
    }
    var bit = n * 64;
    while (bit > 0) {
        bit -= 1;
        // r = r << 1 | a 的这一位
        var carry: u64 = (ua[bit / 64] >> #trunc(u6, bit % 64)) & 1;
        for i in [0..n) {
            const next = r[i] >> 63;
            r[i] = (r[i] << 1) | carry;
            carry = next;
        }
        if (carry != 0 or !less(&r, &ub, n)) {
            subtract(&r, &ub, n);
            q[bit / 64] |= (1 as u64) << #trunc(u6, bit % 64);
        }
    }
    const out = if (rem) &r else &q;
    if ((rem and neg_a) or (!rem and neg_a != neg_b)) negate(out, n);
    for i in [0..n) { dst[i] = out[i]; }
}

// dst = a 移 amount 位；amount 小于 64n（调用方查过或取过模）。
// 右移时把最高段以上看成补的段（算术右移补符号位，逻辑右移补 0），两种右移就是同一个式子
export fn bs_wide_shift(dst: [*]u64, a: [*]const u64, amount: u64, shape: u32) void {
    const n = (shape & 0xff) as usize;
    const kind = (shape >> 9) & 3;
    const words = (amount / 64) as usize;
    const bits = #trunc(u6, amount % 64);
    const back = #trunc(u6, (64 - (bits as u32)) % 64); // bits 是 0 时不用
    const fill: u64 = if (kind == 2 and a[n - 1] >> 63 != 0) 0xffffffffffffffff else 0;
    var out: [max_limbs]u64 = undefined;
    for i in [0..n) {
        if (kind == 0) {
            const here: u64 = if (i >= words) a[i - words] else 0;
            const below: u64 = if (i >= words + 1) a[i - words - 1] else 0;
            out[i] = if (bits == 0) here else (here << bits) | (below >> back);
        } else {
            const here: u64 = if (i + words < n) a[i + words] else fill;
            const above: u64 = if (i + words + 1 < n) a[i + words + 1] else fill;
            out[i] = if (bits == 0) here else (here >> bits) | (above << back);
        }
    }
    for i in [0..n) { dst[i] = out[i]; }
}

// a * b 的低 64 位，高 64 位写进 hi（拆成 32 位的两半乘）
fn mul_64(a: u64, b: u64, hi: *u64) u64 {
    const a0 = a & 0xffffffff;
    const a1 = a >> 32;
    const b0 = b & 0xffffffff;
    const b1 = b >> 32;
    const p00 = a0 * b0;
    const p01 = a0 * b1;
    const p10 = a1 * b0;
    const mid = (p00 >> 32) + (p01 & 0xffffffff) + (p10 & 0xffffffff);
    hi.* = a1 * b1 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
    return (mid << 32) | (p00 & 0xffffffff);
}

// x = -x（取反加一）
fn negate(x: *[max_limbs]u64, n: usize) void {
    var carry: u64 = 1;
    for i in [0..n) {
        const v = ~x[i] +% carry;
        carry = if (carry == 1 and v == 0) 1 else 0;
        x[i] = v;
    }
}

fn less(x: *const [max_limbs]u64, y: *const [max_limbs]u64, n: usize) bool {
    var i = n;
    while (i > 0) {
        i -= 1;
        if (x[i] != y[i]) return x[i] < y[i];
    }
    return false;
}

fn subtract(x: *[max_limbs]u64, y: *const [max_limbs]u64, n: usize) void {
    var borrow: u64 = 0;
    for i in [0..n) {
        const d = x[i] -% y[i];
        const v = d -% borrow;
        borrow = if (x[i] < y[i] or d < borrow) 1 else 0;
        x[i] = v;
    }
}
