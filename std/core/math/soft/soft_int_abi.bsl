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

// ---------------------------------------------------------------- 128 位整数和浮点互转（LLVM 把 i128 的 sitofp、fptosi 这些变成调这几个；自己的后端就地展开，算法一样）
// 只用 u64 和浮点互转、移位：整数转浮点先右移 s 位成 64 位、移出去的不是 0 就在最低位记 1（粘滞位：只舍入一次），转完乘 2^s（准的）；
// 浮点转整数按位拆出尾数和指数再移位，越界的饱和（同 as 的语义，NaN 是 0）

fn pow2(s: u32) f64 {
    return #bit_cast(f64, ((1023 + s) as u64) << 52);
}

fn u128_to(F: type, x: u128) F {
    const hi = #trunc(u64, x >> 64);
    if (hi == 0) return #trunc(u64, x) as F;
    const s = 64 - #clz(hi); // 1…64
    const lost = x << ((128 - s) as u7);
    const v = #trunc(u64, x >> (s as u7)) | (if (lost != 0) 1 as u64 else 0);
    return (v as F) * (pow2(s) as F);
}

fn i128_to(F: type, x: i128) F {
    if (x >= 0) return u128_to(F, x as u128);
    const r = u128_to(F, ~#bit_cast(u128, x) +% 1); // 绝对值（最小值的也对：2^127）
    return -r;
}

// a 的整数部分（向 0 截断），超过 2^128 的饱和到最大，负数和 NaN 给 0
fn to_u128(a: f64) u128 {
    if (!(a >= 1.0)) return 0;
    if (a < 18446744073709551616.0) return (a as u64) as u128;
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
// ---------------------------------------------------------------- 比 128 位宽的整数（自己的后端调）
// 值按 64 位一段的小端数组（n 段，至多 16 段即 1024 位）。只用 u64 的运算（Windows 上 u128 也走这些函数，不然自己调自己）；
// 教科书写法：乘按段 O(n²)、除按位移减；都只算到两边真有的段（高处全 0 的段跳过）——编译器的常量是 i512、值多半很小，
// 以前整 8 段地乘、整 512 位地除，release 档的编译器有一半时间在这里（2026-12-18 量过）。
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
    const la = used(&ua, n);
    const lb = used(&ub, n);
    var full: [2 * max_limbs]u64 = undefined;
    for i in [0 .. 2 * n) { full[i] = 0; }
    for i in [0..la) {
        var carry: u64 = 0;
        for j in [0..lb) { // 积 + 这一段 + 进位不超过 128 位：高半不会溢出
            var hi: u64 = 0;
            const lo = mul_64(ua[i], ub[j], &hi);
            const s1 = lo +% full[i + j];
            if (s1 < lo) hi += 1;
            const s2 = s1 +% carry;
            if (s2 < s1) hi += 1;
            full[i + j] = s2;
            carry = hi;
        }
        full[i + lb] = carry;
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
    const la = used(&ua, n);
    if (la <= 1 and used(&ub, n) <= 1) { // 两边都装得进一段：直接除
        q[0] = ua[0] / ub[0];
        r[0] = ua[0] % ub[0];
    }
    var bit: usize = if (la <= 1 and used(&ub, n) <= 1) 0 else la * 64; // 被除数高处全 0 的位不用走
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

// 下面几个的参数和 bs_wide_mul 一样（dst、a、b、shape），用不着的不看；后端只在位数是 64 的倍数时调（高出 bits 的位不用另外截）

// #pop_count、#ctz、#clz（选项 0、1、2）：给出个数；全是 0 的 ctz、clz 是 64n
export fn bs_wide_count(_dst: [*]u64, a: [*]const u64, _b: u64, shape: u32) u64 {
    const n = (shape & 0xff) as usize;
    const op = (shape >> 9) & 3;
    var r: u64 = 0;
    if (op == 0) {
        for i in [0..n) { r += #pop_count(a[i]) as u64; }
        return r;
    }
    for k in [0..n) {
        const i = if (op == 1) k else n - 1 - k; // ctz 从低段找，clz 从高段找
        if (a[i] != 0) return r + (if (op == 1) #ctz(a[i]) else #clz(a[i])) as u64;
        r += 64;
    }
    return r;
}

// #min、#max（选项 0、1）
export fn bs_wide_minmax(dst: [*]u64, a: [*]const u64, b: [*]const u64, shape: u32) void {
    const n = (shape & 0xff) as usize;
    const signed = shape & 0x100 != 0;
    const want_max = (shape >> 9) & 1 != 0;
    var order: i32 = 0; // a 比 b：-1、0、1
    var i = n;
    while (i > 0 and order == 0) {
        i -= 1;
        if (a[i] == b[i]) continue;
        const lt = if (signed and i == n - 1) #bit_cast(i64, a[i]) < #bit_cast(i64, b[i]) else a[i] < b[i];
        order = if (lt) -1 else 1;
    }
    const src = if ((want_max and order < 0) or (!want_max and order > 0)) b else a;
    for k in [0..n) { dst[k] = src[k]; }
}

// #rotl、#rotr（选项 0、1）：转的量是 b 整个值按 64n 取模（负数按补码，同 LLVM 的 fshl / fshr）
export fn bs_wide_rotate(dst: [*]u64, a: [*]const u64, b: [*]const u64, shape: u32) void {
    const n = (shape & 0xff) as usize;
    const total = 64 * (n as u64);
    const step = (0xffffffffffffffff % total + 1) % total; // 2^64 按 total 取模
    var r: u64 = 0;
    var i = n;
    while (i > 0) {
        i -= 1;
        r = (r * step + b[i] % total) % total; // r、step 都小于 total（至多 1024）：乘积放得下
    }
    if ((shape >> 9) & 1 != 0) r = (total - r) % total; // 右转 r 就是左转 64n - r
    const words = (r / 64) as usize;
    const bits = #trunc(u6, r % 64);
    const back = #trunc(u6, (64 - (bits as u32)) % 64);
    var out: [max_limbs]u64 = undefined;
    for k in [0..n) {
        const here = a[(k + n - words) % n];
        const below = a[(k + 2 * n - words - 1) % n];
        out[k] = if (bits == 0) here else (here << bits) | (below >> back);
    }
    for k in [0..n) { dst[k] = out[k]; }
}

// #abs：有符号的负数取反（最小值回绕成它自己），无符号的原样
export fn bs_wide_abs(dst: [*]u64, a: [*]const u64, _b: u64, shape: u32) void {
    const n = (shape & 0xff) as usize;
    var x: [max_limbs]u64 = undefined;
    for i in [0..n) { x[i] = a[i]; }
    if (shape & 0x100 != 0 and x[n - 1] >> 63 != 0) negate(&x, n);
    for i in [0..n) { dst[i] = x[i]; }
}

// 转浮点（选项 0 是 f64、1 是 f32），给出 f64 的位：同 __floattidf，最高位往下取 64 位、更低的不是 0 就记粘滞位，转完乘 2^s；
// f32 的在这里就舍入到 24 位（后端再转成 f32 是准的，太大的成无穷）
export fn bs_wide_to_float(_dst: [*]u64, a: [*]const u64, _b: u64, shape: u32) u64 {
    const n = (shape & 0xff) as usize;
    const single = (shape >> 9) & 1 != 0;
    var x: [max_limbs]u64 = undefined;
    for i in [0..n) { x[i] = a[i]; }
    const neg = shape & 0x100 != 0 and x[n - 1] >> 63 != 0;
    if (neg) negate(&x, n);
    var top = n;
    while (top > 0 and x[top - 1] == 0) top -= 1;
    if (top == 0) return 0;
    var v = x[0];
    var s: u32 = 0;
    if (top > 1) {
        s = ((top - 1) * 64) as u32 - #clz(x[top - 1]) as u32 + 1; // 右移 s 位以后最高位在第 63 位
        const words = (s / 64) as usize;
        const bits = #trunc(u6, s % 64);
        v = x[words] >> bits;
        if (bits != 0 and words + 1 < n) v |= x[words + 1] << #trunc(u6, 64 - (bits as u32));
        var lost = bits != 0 and x[words] << #trunc(u6, 64 - (bits as u32)) != 0;
        for i in [0..words) { lost = lost or x[i] != 0; }
        if (lost) v |= 1;
    }
    var f = if (single) (v as f32) as f64 else v as f64;
    f *= pow2(s); // s 至多 1024 - 64：2^s 是准的；乘出来超过 f64 的成无穷
    return #bit_cast(u64, if (neg) -f else f);
}

// 浮点（f64 的位，f32 的先转成 f64）转 n 段的整数（同 as：向零截断，越界饱和，NaN 是 0）
export fn bs_wide_from_float(dst: [*]u64, _a: [*]const u64, bits: u64, shape: u32) void {
    const n = (shape & 0xff) as usize;
    const signed = shape & 0x100 != 0;
    for i in [0..n) { dst[i] = 0; }
    const e = ((bits >> 52) & 0x7ff) as u32;
    if (e == 0x7ff and bits & ((1 << 52) - 1) != 0) return; // NaN
    if (e < 1023) return; // 绝对值小于 1
    const neg = bits >> 63 != 0;
    if (neg and !signed) return; // 负的饱和到 0
    const total = 64 * (n as u32);
    const exp = e - 1023; // 值在 [2^exp, 2^(exp + 1)) 里
    if (exp >= (if (signed) total - 1 else total)) { // 越界（含无穷）：有符号的饱和到最小 / 最大，无符号的全是 1
        for i in [0..n) { dst[i] = if (signed and neg) 0 else 0xffffffffffffffff; }
        if (signed) dst[n - 1] = if (neg) 1 << 63 else 0x7fffffffffffffff;
        return;
    }
    const m = (bits & ((1 << 52) - 1)) | (1 << 52);
    if (exp < 52) {
        dst[0] = m >> #trunc(u6, 52 - exp);
    } else {
        const shift = exp - 52;
        const word = (shift / 64) as usize;
        const b = #trunc(u6, shift % 64);
        dst[word] = m << b;
        if (b != 0 and word + 1 < n) dst[word + 1] = m >> #trunc(u6, 64 - (b as u32));
    }
    if (neg) { // 取反加一
        var carry: u64 = 1;
        for i in [0..n) {
            const v = ~dst[i] +% carry;
            carry = if (carry == 1 and v == 0) 1 else 0;
            dst[i] = v;
        }
    }
}

// x 的低 n 段里真有的段数（最高的不是 0 的段 + 1；全是 0 是 0）
fn used(x: *const [max_limbs]u64, n: usize) usize {
    var k = n;
    while (k > 0 and x[k - 1] == 0) k -= 1;
    return k;
}

// a * b 的低 64 位，高 64 位写进 hi（拆成 32 位的两半乘；两边都装得进 32 位时直接乘）
fn mul_64(a: u64, b: u64, hi: *u64) u64 {
    if ((a | b) >> 32 == 0) {
        hi.* = 0;
        return a * b;
    }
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
