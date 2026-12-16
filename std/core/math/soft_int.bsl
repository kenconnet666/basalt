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
    return #bit_cast(i64, join(#bit_cast(u32, top >> (n as u5)), (lo32(u) >> (n as u5)) | (hi32(u) << ((32 - n) as u5))));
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

// x86_64 的 divq 把 RDX:RAX 除以一个 64 位数。先除高半部，使第二次的商一定装得进寄存器。
// #asm 只返回商，余数用低 64 位的回绕乘减还原。调用方已经排除了零除数。
fn small_divisor(n: u128, d: u64, rem: ?*u128) u128 {
    if (builtin.arch == "x86_64") {
        const hi = #trunc(u64, n >> 64);
        const lo = #trunc(u64, n);
        const top = if (hi >= d) hi / d else 0;
        const carry = hi -% top *% d;
        const low = #asm("movq {2}, %rdx\n\tdivq {3}", .{
            .out = .{ "={rax}", u64 },
            .in = .{ .{ "0", lo }, .{ "r", carry }, .{ "r", d } },
            .clobber = .{ "rdx", "cc" },
            .pure = true,
        });
        if (rem) |r| r.* = lo -% low *% d;
        return ((top as u128) << 64) | low;
    } else {
        unreachable;
    }
}

// 无符号的商。除数为零时 trap，语言的 / 和 % 在两档都会先检查。
// 移位相减：除数先左移到和被除数最高位对齐，再一位位往回试
pub fn udivmod(T: type, n: T, d: T, rem: ?*T) T {
    if (d == 0) #trap();
    if (n < d) {
        if (rem) |r| r.* = n;
        return 0;
    }
    if (T == u128 and builtin.arch == "x86_64") {
        if (d >> 64 == 0) return small_divisor(n, #trunc(u64, d), rem);
    }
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
    if (rem) |r| r.* = nn;
    return q;
}

// 有符号的商（向 0 截断）；余数的符号同被除数（同 C）。最小值除以 -1 回绕（C 里是未定义行为）
pub fn sdivmod(T: type, n: T, d: T, rem: ?*T) T {
    const U = #Int(.unsigned, #bits(T));
    const un = if (n < 0) 0 -% #bit_cast(U, n) else #bit_cast(U, n);
    const ud = if (d < 0) 0 -% #bit_cast(U, d) else #bit_cast(U, d);
    var r: U = 0;
    const q = udivmod(U, un, ud, &r);
    if (rem) |p| p.* = if (n < 0) 0 -% #bit_cast(T, r) else #bit_cast(T, r);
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
        #expect(clz32(w) == #clz(w) and ctz32(w) == #ctz(w) and popcount32(w) == #pop_count(w)) catch |err| return err;
        #expect(clz64(x) == #clz(x) and ctz64(x) == #ctz(x) and popcount64(x) == #pop_count(x)) catch |err| return err;
        #expect(mul64(x, y) == x *% y and mul32_wide(w, #trunc(u32, y)) == (w as u64) * (#trunc(u32, y) as u64)) catch |err| return err;
        const n = (i % 64) as u32;
        #expect(shl64(y, n) == y << (n as u6) and shr64(y, n) == y >> (n as u6)) catch |err| return err;
        #expect(sar64(#bit_cast(i64, y), n) == #bit_cast(i64, y) >> (n as u6)) catch |err| return err;
    }
    #expect(clz32(0) == 32 and ctz64(0) == 64 and clz64(1) == 63) catch |err| return err;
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
        #expect(udivmod(u64, n, d, &r64) == n / d and r64 == n % d) catch |err| return err;
        const n32 = #trunc(u32, n);
        const d32 = #max(#trunc(u32, d), 1);
        var r32: u32 = 0;
        #expect(udivmod(u32, n32, d32, &r32) == n32 / d32 and r32 == n32 % d32) catch |err| return err;
        const sn = #bit_cast(i64, n);
        const sd = #bit_cast(i64, d);
        var sr: i64 = 0;
        #expect(sdivmod(i64, sn, sd, &sr) == sn / sd and sr == sn % sd) catch |err| return err; // 同 C：向 0 截断，余数的符号同被除数
        const sn32 = #bit_cast(i32, n32);
        const sd32 = #bit_cast(i32, d32);
        var sr32: i32 = 0;
        #expect(sdivmod(i32, sn32, sd32, &sr32) == sn32 / sd32 and sr32 == sn32 % sd32) catch |err| return err;
    }
    // 最小值除以 -1：回绕（basalt 的 / 也是这样定的）
    var r: i32 = 1;
    #expect(sdivmod(i32, -2147483647 - 1, -1, &r) == -2147483647 - 1 and r == 0) catch |err| return err;
}
