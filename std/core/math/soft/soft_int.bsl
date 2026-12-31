//*
整数运算的软件实现：除法和余数、前导 / 末尾的 0、1 的个数、64 位的乘和移位——给没有这些指令的目标用
（Cortex-M0 没有除法、clz，32 位的 Cortex-M 上 64 位的除法；std.cortex_m 的 builtins 用它们导出 `__aeabi_uidiv`、`__udivmoddi4`、`__clzsi2` 这些）。

**不能用自己实现的那种运算**（会调回自己）：M0 上 u32 的 `#clz` 就是 `__clzsi2`、u64 的乘是 `__aeabi_lmul`、按变量移位 u64 是 `__aeabi_llsl`，
debug 档带溢出检查的 u32 乘（`*`）也要 32×32→64 的乘（`__aeabi_lmul`）：证明装得下的乘写 `*%`。
所以 32 位的只用移位、加减、比较、乘出低 32 位（M0 都有），64 位的拆成两个 32 位做；除法里按变量的 u64 移位只有一次（调 `__aeabi_llsl`，它不回到这里）。
2026-12-14（嵌入式第三步，自己定的：照 compiler-rt 的 udivmodsi4 / udivmoddi4 的移位相减，好验证；宿主上和硬件的结果对拍）。
*//

import builtin;

// ---------------------------------------------------------------- 32 位

// 前导 0 的个数（0 是 32）：二分，不用 #clz
pub fn clz32(x0: u32) u32 {
    if (x0 == 0) return 32;
    var x = x0;
    var n: u32 = 0;
    if (x & 0xFFFF_0000 == 0) {
        n += 16;
        x <<= 16;
    }
    if (x & 0xFF00_0000 == 0) {
        n += 8;
        x <<= 8;
    }
    if (x & 0xF000_0000 == 0) {
        n += 4;
        x <<= 4;
    }
    if (x & 0xC000_0000 == 0) {
        n += 2;
        x <<= 2;
    }
    if (x & 0x8000_0000 == 0) n += 1;
    return n;
}

// 末尾 0 的个数（0 是 32）：留下最低的 1 再数它前面的 0
pub fn ctz32(x: u32) u32 {
    if (x == 0) return 32;
    return 31 - clz32(x & (~x +% 1));
}

// 1 的个数（Hacker's Delight 的按位并行加）
pub fn popcount32(x0: u32) u32 {
    var x = x0 - ((x0 >> 1) & 0x5555_5555);
    x = (x & 0x3333_3333) + ((x >> 2) & 0x3333_3333);
    x = (x + (x >> 4)) & 0x0F0F_0F0F;
    return (x *% 0x0101_0101) >> 24;
}

// 32 × 32 → 64（M0 的乘只出低 32 位：拆成 16 位乘）。乘用 *%：16 位乘 16 位装得下，而 debug 档带检查的 * 在 M0 上
// 要 32×32→64 的乘（__aeabi_lmul），会调回这里
pub fn mul32_wide(a: u32, b: u32) u64 {
    const a0 = a & 0xFFFF;
    const a1 = a >> 16;
    const b0 = b & 0xFFFF;
    const b1 = b >> 16;
    const p00 = a0 *% b0;
    const p01 = a0 *% b1;
    const p10 = a1 *% b0;
    const p11 = a1 *% b1;
    const mid = (p00 >> 16) + (p01 & 0xFFFF) + (p10 & 0xFFFF);
    return join(p11 + (p01 >> 16) + (p10 >> 16) + (mid >> 16), (p00 & 0xFFFF) | (mid << 16));
}

// ---------------------------------------------------------------- 64 位（拆成两个 32 位）

fn hi32(x: u64) u32 {
    return #trunc(u32, x >> 32); // 常量位数的 u64 移位：LLVM 直接拆成 32 位的，不调运行时
}

fn lo32(x: u64) u32 {
    return #trunc(u32, x);
}

fn join(hi: u32, lo: u32) u64 {
    return ((hi as u64) << 32) | (lo as u64);
}

pub fn clz64(x: u64) u32 {
    const h = hi32(x);
    return if (h != 0) clz32(h) else 32 + clz32(lo32(x));
}

pub fn ctz64(x: u64) u32 {
    const l = lo32(x);
    return if (l != 0) ctz32(l) else 32 + ctz32(hi32(x));
}

pub fn popcount64(x: u64) u32 {
    return popcount32(lo32(x)) + popcount32(hi32(x));
}

// 64 位的乘、留低 64 位（M0 的 __aeabi_lmul）
pub fn mul64(a: u64, b: u64) u64 {
    const p = mul32_wide(lo32(a), lo32(b));
    const cross = (lo32(a) *% hi32(b)) +% (hi32(a) *% lo32(b)); // 只进高 32 位：低 32 位就够
    return join(hi32(p) +% cross, lo32(p));
}

// 按变量位数移位（n < 64；M0 的 __aeabi_llsl / __aeabi_llsr / __aeabi_lasr）
pub fn shl64(x: u64, n: u32) u64 {
    if (n == 0) return x;
    if (n >= 32) return join(lo32(x) << ((n - 32) as u5), 0);
    return join((hi32(x) << (n as u5)) | (lo32(x) >> ((32 - n) as u5)), lo32(x) << (n as u5));
}

pub fn shr64(x: u64, n: u32) u64 {
    if (n == 0) return x;
    if (n >= 32) return join(0, hi32(x) >> ((n - 32) as u5));
    return join(hi32(x) >> (n as u5), (lo32(x) >> (n as u5)) | (hi32(x) << ((32 - n) as u5)));
}

pub fn sar64(x: i64, n: u32) i64 {
    const u = #bit_cast(u64, x);
    if (n == 0) return x;
    const top = #bit_cast(i32, hi32(u));
    if (n >= 32) return #bit_cast(i64, join(#bit_cast(u32, top >> 31), #bit_cast(u32, top >> ((n - 32) as u5))));
    return #bit_cast(
        i64, join(#bit_cast(u32, top >> (n as u5)), (lo32(u) >> (n as u5)) | (hi32(u) << ((32 - n) as u5)))
    );
}

// ---------------------------------------------------------------- 除法和余数

fn clz_of(T: type, x: T) u32 {
    if (#bits(T) == 32) {
        return clz32(x);
    } else if (#bits(T) == 64) {
        return clz64(x);
    } else if (#bits(T) == 128) {
        return #clz(x);
    } else {
        #compile_error("soft_int.udivmod: u32, u64 or u128");
    }
}

// (hi:lo) / d，hi 要比 d 小。x86-64 有这条指令
fn div21(hi: u64, lo: u64, d: u64, left: *u64) u64 {
    if (builtin.arch == "x86_64") {
        const q = #asm("movq {2}, %rdx\n\tdivq {3}", .{
            .out = .{ "={rax}", u64 },
            .in = .{ .{ "0", lo }, .{ "r", hi }, .{ "r", d } },
            .clobber = .{ "rdx", "cc" },
            .pure = true,
        });
        left.* = lo -% q *% d;
        return q;
    } else return div21_soft(hi, lo, d, left);
}

// 别的 64 位机器：先把除数顶到最高位，32 位一段除两次（Hacker's Delight 的 divlu）
fn div21_soft(hi: u64, lo: u64, d: u64, left: *u64) u64 {
    const half: u64 = 1 << 32;
    const low: u64 = half - 1;
    const s = #clz(d) as u6;
    const v = d << s;
    const top = if (s == 0) hi else (hi << s) | (lo >> (0 -% s));
    const rest = lo << s;
    var q1 = top / (v >> 32);
    var over = top -% q1 *% (v >> 32);
    while (q1 >= half or q1 *% (v & low) > ((over << 32) | (rest >> 32))) {
        q1 -%= 1;
        over +%= v >> 32;
        if (over >= half) break;
    }
    const next = (top << 32) +% (rest >> 32) -% q1 *% v;
    var q0 = next / (v >> 32);
    over = next -% q0 *% (v >> 32);
    while (q0 >= half or q0 *% (v & low) > ((over << 32) | (rest & low))) {
        q0 -%= 1;
        over +%= v >> 32;
        if (over >= half) break;
    }
    const q = (q1 << 32) +% q0;
    left.* = lo -% q *% d;
    return q;
}

// 64 位机器上 128 位的：除数不到 64 位的除两段，别的先估一段（至多差一）
fn div128(n: u128, d: u128, rem: ?*u128) u128 {
    const n1 = #trunc(u64, n >> 64);
    const d1 = #trunc(u64, d >> 64);
    var left: u64 = 0;
    if (d1 == 0) {
        const d0 = #trunc(u64, d);
        const top = if (n1 >= d0) n1 / d0 else 0;
        const q0 = div21(n1 -% top *% d0, #trunc(u64, n), d0, &left);
        if (rem != null) rem.* = left;
        return ((top as u128) << 64) | q0;
    }
    if (n < d) {
        if (rem != null) rem.* = n;
        return 0;
    }
    const s = #clz(d1) as u7;
    const half = n >> 1;
    var q = div21(#trunc(u64, half >> 64), #trunc(u64, half), #trunc(u64, (d << s) >> 64), &left);
    q = ((q as u128 << s) >> 63) as u64;
    if (q != 0) q -= 1;
    var r = n -% (q as u128) *% d;
    if (r >= d) { q += 1; r -%= d; }
    if (rem != null) rem.* = r;
    return q;
}

/// n 段（一段 64 位，低的在前）的除法，64 位的机器用：Knuth 的 D 算法。LLVM 把 128 位以上的除法展开成一位位移着减，256 位的一次
/// 要一两微秒；编译器把它们换成调这里（llvm/ops.bsl）。最多 most_limbs 段
pub fn divmod_limbs(q: [*]u64, r: [*]u64, num: [*]const u64, den: [*]const u64, n: usize) void {
    var m = n; // 被除数、除数实际有几段
    while (m > 1 and num[m - 1] == 0) m -= 1;
    var k = n;
    while (k > 1 and den[k - 1] == 0) k -= 1;
    for i in [0..n) { q[i] = 0; r[i] = 0; }
    var left: u64 = 0;
    if (k == 1) {
        var i = m;
        while (i != 0) { i -= 1; q[i] = div21(left, num[i], den[0], &left); }
        r[0] = left;
        return;
    }
    if (m < k) {
        for i in [0..m) { r[i] = num[i]; }
        return;
    }
    var u: [most_limbs + 1]u64 = undefined;
    var v: [most_limbs]u64 = undefined;
    const s = #clz(den[k - 1]) as u32; // 除数顶到最高位，一段商至多估大 2
    _ = shift_up(&v, den, k, s);
    u[m] = shift_up(&u, num, m, s);
    var j = m - k + 1;
    while (j != 0) {
        j -= 1;
        const top = u[j + k];
        var guess: u64 = ~(0 as u64);
        var over: u64 = 0;
        var fits = true; // over 还在一段里：估大了的要再看下一段
        if (top >= v[k - 1]) { // 只会正好相等
            over = u[j + k - 1] +% top;
            fits = over >= top;
        } else guess = div21(top, u[j + k - 1], v[k - 1], &over);
        while (fits and guess as u128 *% v[k - 2] > ((over as u128) << 64 | u[j + k - 2])) {
            guess -%= 1;
            over +%= v[k - 1];
            fits = over >= v[k - 1];
        }
        var borrow: u64 = 0;
        for i in [0..k) {
            const p = guess as u128 *% v[i] +% borrow;
            const low = #trunc(u64, p);
            borrow = #trunc(u64, p >> 64) +% (if (u[i + j] < low) 1 else 0);
            u[i + j] -%= low;
        }
        const short = top < borrow;
        u[j + k] = top -% borrow;
        if (short) { // 还是估大了一：补回去
            guess -%= 1;
            var carry: u64 = 0;
            for i in [0..k) {
                const x = u[i + j] as u128 +% v[i] +% carry;
                u[i + j] = #trunc(u64, x);
                carry = #trunc(u64, x >> 64);
            }
            u[j + k] +%= carry;
        }
        q[j] = guess;
    }
    for i in [0..k) { r[i] = if (s == 0) u[i] else (u[i] >> s as u6) | (u[i + 1] << (64 - s) as u6); }
}

pub const most_limbs = 64;

// 左移 s（不到 64）位，给移出去的
fn shift_up(to: [*]u64, from: [*]const u64, n: usize, s: u32) u64 {
    var out: u64 = 0;
    for i in [0..n) {
        const x = from[i];
        to[i] = if (s == 0) x else (x << s as u6) | out;
        out = if (s == 0) 0 else x >> (64 - s) as u6;
    }
    return out;
}

// 无符号的商。除数为零时 trap，语言的 / 和 % 在两档都会先检查。
// 移位相减：除数先左移到和被除数最高位对齐，再一位位往回试
pub fn udivmod(T: type, n: T, d: T, rem: ?*T) T {
    if (d == 0) #trap();
    if (n < d) {
        if (rem != null) rem.* = n;
        return 0;
    }
    if (comptime T == u128 and #bits(usize) == 64) return div128(n, d, rem);
    const Sh = #Int(.unsigned, if (#bits(T) == 128) 7 else if (#bits(T) == 64) 6 else 5);
    const shift = clz_of(T, d) - clz_of(T, n);
    var dd = d << (shift as Sh); // 唯一一次按变量移位
    var nn = n;
    var q: T = 0;
    var left = shift + 1;
    while (true) {
        q <<= 1;
        if (nn >= dd) {
            nn -= dd;
            q |= 1;
        }
        left -= 1;
        if (left == 0) break;
        dd >>= 1;
    }
    if (rem != null) rem.* = nn;
    return q;
}

// 有符号的商（向 0 截断）；余数的符号同被除数（同 C）。最小值除以 -1 回绕（C 里是未定义行为）
pub fn sdivmod(T: type, n: T, d: T, rem: ?*T) T {
    const U = #Int(.unsigned, #bits(T));
    const un = if (n < 0) 0 -% #bit_cast(U, n) else #bit_cast(U, n);
    const ud = if (d < 0) 0 -% #bit_cast(U, d) else #bit_cast(U, d);
    var r: U = 0;
    const q = udivmod(U, un, ud, &r);
    if (rem != null) rem.* = if (n < 0) 0 -% #bit_cast(T, r) else #bit_cast(T, r);
    return if ((n < 0) != (d < 0)) 0 -% #bit_cast(T, q) else #bit_cast(T, q);
}

// ---------------------------------------------------------------- 测试：和宿主的硬件比

test "软件的整数运算：clz、ctz、popcount、64 位的乘和移位，同硬件一样" {
    var s: u64 = 0x9e3779b97f4a7c15;
    for i in [0..20000) {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        const x = s >> ((i % 64) as u6); // 各种长度
        const y = s *% 0x2545_f491_4f6c_dd1d;
        const w = #trunc(u32, x);
        try #expect(clz32(w) == #clz(w) and ctz32(w) == #ctz(w) and popcount32(w) == #pop_count(w));
        try #expect(clz64(x) == #clz(x) and ctz64(x) == #ctz(x) and popcount64(x) == #pop_count(x));
        try #expect(mul64(x, y) == x *% y and mul32_wide(w, #trunc(u32, y)) == (w as u64) * (#trunc(u32, y) as u64));
        const n = (i % 64) as u32;
        try #expect(shl64(y, n) == y << (n as u6) and shr64(y, n) == y >> (n as u6));
        try #expect(sar64(#bit_cast(i64, y), n) == #bit_cast(i64, y) >> (n as u6));
    }
    try #expect(clz32(0) == 32 and ctz64(0) == 64 and clz64(1) == 63);
}

test "软件的整数运算：32、64 位的有符号、无符号除法和余数，同硬件一样" {
    var s: u64 = 0x1234567887654321;
    for i in [0..20000) {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        const n = s >> ((i % 64) as u6);
        var d = (s *% 0x9e37_79b9_7f4a_7c15) >> (((i / 64) % 64) as u6);
        if (d == 0) d = 1;
        var r64: u64 = 0;
        try #expect(udivmod(u64, n, d, &r64) == n / d and r64 == n % d);
        const n32 = #trunc(u32, n);
        const d32 = #max(#trunc(u32, d), 1);
        var r32: u32 = 0;
        try #expect(udivmod(u32, n32, d32, &r32) == n32 / d32 and r32 == n32 % d32);
        const sn = #bit_cast(i64, n);
        const sd = #bit_cast(i64, d);
        var sr: i64 = 0;
        try #expect(sdivmod(i64, sn, sd, &sr) == sn / sd and sr == sn % sd); // 同 C：向 0 截断，余数的符号同被除数
        const sn32 = #bit_cast(i32, n32);
        const sd32 = #bit_cast(i32, d32);
        var sr32: i32 = 0;
        try #expect(sdivmod(i32, sn32, sd32, &sr32) == sn32 / sd32 and sr32 == sn32 % sd32);
    }
    // 最小值除以 -1：回绕（basalt 的 / 也是这样定的）
    var r: i32 = 1;
    try #expect(sdivmod(i32, -2147483647 - 1, -1, &r) == -2147483647 - 1 and r == 0);
}

test "软件的整数运算：128 位和更宽的除法，商 × 除数 + 余数是被除数、余数比除数小" {
    if (comptime #bits(usize) != 64) return;
    var s: u64 = 0x1234567887654321;
    const next: Fn() u64 = || => {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return switch (s >> 61) { 0 => 0, 1 => ~(0 as u64), 2 => 1 as u64 << 63, else => s *% 0x9e37_79b9_7f4a_7c15 };
    };
    for i in [0 as u32 .. 20000) {
        const n = ((next() as u128) << 64 | next()) >> (i % 128) as u7;
        const d = #max(((next() as u128) << 64 | next()) >> (i / 128 % 128) as u7, 1);
        var r: u128 = 0;
        const q = udivmod(u128, n, d, &r);
        try #expect(r < d and q *% d +% r == n and (q == 0 or q <= n / 1));
    }
    for _ in [0..20000) { // 软件的那份和直接算的
        const d = #max(next(), 1);
        const hi = next() % d;
        const lo = next();
        var left: u64 = 0;
        const q = div21_soft(hi, lo, d, &left);
        try #expect(left < d and q as u128 * d + left == (hi as u128 << 64 | lo));
    }
    for i in [0 as u32 .. 20000) {
        const n = 3 + (i % 6) as usize;
        var num: [8]u64 = undefined;
        var den: [8]u64 = undefined;
        for k in [0..n) { num[k] = next(); den[k] = if (k < 1 + (i / 6) as usize % n) next() else 0; }
        if (den[0..n].all(|x| => x == 0)) den[0] = 3;
        var q: [8]u64 = undefined;
        var r: [8]u64 = undefined;
        divmod_limbs(&q, &r, &num, &den, n);
        var back: [8]u64 = r; // q × den + r
        for x in [0..n) {
            var carry: u64 = 0;
            for y in [0 .. n - x) {
                const p = q[x] as u128 *% den[y] +% back[x + y] +% carry;
                back[x + y] = #trunc(u64, p);
                carry = #trunc(u64, p >> 64);
            }
        }
        try #expect(back[0..n].eql(num[0..n]));
        var smaller = false;
        var k = n;
        while (k != 0) { k -= 1; if (r[k] != den[k]) { smaller = r[k] < den[k]; break; } }
        try #expect(smaller);
    }
}
