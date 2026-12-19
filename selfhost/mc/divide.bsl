//*
除以常量换成乘高位再移位（各架构的后端共用；照 Hacker's Delight 第 10 章的 magicu2 / magic，同 LLVM 的
UnsignedDivisionByConstantInfo / SignedDivisionByConstantInfo）。都按 64 位算：窄的整数在寄存器里已经按自己的符号扩到 64 位，
扩出来的值除以同一个数，商一样。

无符号（d >= 2、不是 2 的幂）：t = 乘积的高 64 位(n, magic)；add 为 false 时 商 = t >> shift，
为 true 时（magic 要 65 位）商 = (((n - t) >> 1) + t) >> (shift - 1)。
有符号（|d| >= 2、不是 2 的幂）：q = 有符号乘积的高 64 位(n, magic)；d > 0 且 magic < 0 时 q += n，d < 0 且 magic > 0 时 q -= n；
q 算术右移 shift 位；再加上 q 的符号位（q >> 63 逻辑右移），往零取整。
*//

pub const Unsigned = struct { magic: u64, shift: u32, add: bool };
pub const Signed = struct { magic: i64, shift: u32 };

pub fn unsigned(d: u64) Unsigned {
    const two63: u64 = 1 << 63;
    var add = false;
    const nc: u64 = ~(0 as u64) - (0 -% d) % d; // 2^64 - 1 - (2^64 - d) % d
    var p: u32 = 63;
    var q1: u64 = two63 / nc;
    var r1: u64 = two63 - q1 * nc;
    var q2: u64 = (two63 - 1) / d;
    var r2: u64 = (two63 - 1) - q2 * d;
    while (true) {
        p += 1;
        if (r1 >= nc - r1) {
            q1 = q1 *% 2 +% 1;
            r1 = r1 *% 2 -% nc;
        } else {
            q1 = q1 *% 2;
            r1 = r1 *% 2;
        }
        if (r2 +% 1 >= d - r2) {
            if (q2 >= two63 - 1) add = true;
            q2 = q2 *% 2 +% 1;
            r2 = r2 *% 2 +% 1 -% d;
        } else {
            if (q2 >= two63) add = true;
            q2 = q2 *% 2;
            r2 = r2 *% 2 +% 1;
        }
        const delta = d - 1 - r2;
        if (!(p < 128 and (q1 < delta or (q1 == delta and r1 == 0)))) break;
    }
    return .{ .magic = q2 +% 1, .shift = p - 64, .add };
}

pub fn signed(d: i64) Signed {
    const two63: u64 = 1 << 63;
    const ad: u64 = if (d < 0) (0 -% #bit_cast(u64, d)) else #bit_cast(u64, d);
    const t: u64 = two63 + (#bit_cast(u64, d) >> 63);
    const anc: u64 = t - 1 - t % ad;
    var p: u32 = 63;
    var q1: u64 = two63 / anc;
    var r1: u64 = two63 - q1 * anc;
    var q2: u64 = two63 / ad;
    var r2: u64 = two63 - q2 * ad;
    while (true) {
        p += 1;
        q1 = q1 *% 2;
        r1 = r1 *% 2;
        if (r1 >= anc) {
            q1 +%= 1;
            r1 -%= anc;
        }
        q2 = q2 *% 2;
        r2 = r2 *% 2;
        if (r2 >= ad) {
            q2 +%= 1;
            r2 -%= ad;
        }
        const delta = ad - r2;
        if (!(q1 < delta or (q1 == delta and r1 == 0))) break;
    }
    var m = #bit_cast(i64, q2 +% 1);
    if (d < 0) m = 0 -% m;
    return .{ .magic = m, .shift = p - 64 };
}

// 2 的幂（d >= 1）给出几次方
pub fn log2_exact(d: u64) ?u32 {
    if (d == 0 or d & (d - 1) != 0) return null;
    return #ctz(d) as u32;
}

// 照生成的指令算一遍（测试用）
fn udiv(n: u64, d: u64) u64 {
    const u = unsigned(d);
    const t = #trunc(u64, ((n as u128) * (u.magic as u128)) >> 64);
    if (!u.add) return t >> u.shift;
    return (((n - t) >> 1) + t) >> (u.shift - 1);
}

fn sdiv(n: i64, d: i64) i64 {
    const s = signed(d);
    var q = #trunc(i64, ((n as i128) * (s.magic as i128)) >> 64);
    if (d > 0 and s.magic < 0) q +%= n;
    if (d < 0 and s.magic > 0) q -%= n;
    q >>= s.shift;
    return q +% #bit_cast(i64, #bit_cast(u64, q) >> 63);
}

test "除以常量：无符号的魔数和真的除法一样（小的、大的除数，边界上的被除数）" {
    const ns = [_]u64{ 0, 1, 2, 3, 9, 10, 99, 100, 12345, 0xffff, 0x10000, 0xffffffff, 0x100000000, 0x7fffffffffffffff, 0x8000000000000000, 0xfffffffffffffffe, 0xffffffffffffffff, 0x123456789abcdef0 };
    var d: u64 = 3;
    while (d < 3000) : (d += 1) {
        if (log2_exact(d) != null) continue;
        for n in ns {
            try #expect(udiv(n, d) == n / d);
            try #expect(udiv(n *% 2654435761, d) == (n *% 2654435761) / d);
        }
    }
    const big = [_]u64{ 0xffffffff, 0x100000001, 1000000007, 10000000000000000000, 0xfffffffffffffffd, 0x8000000000000001, 0xffffffffffffffff };
    for bd in big {
        for n in ns { try #expect(udiv(n, bd) == n / bd); }
    }
}

test "除以常量：有符号的魔数和真的除法一样（往零取整，正负的除数）" {
    const ns = [_]i64{ 0, 1, -1, 2, -2, 7, -7, 100, -100, 12345, -12345, 0x7fffffff, -0x80000000, 0x7fffffffffffffff, -0x7fffffffffffffff, -0x7fffffffffffffff - 1, 0x123456789abcdef };
    var d: i64 = -3000;
    while (d < 3000) : (d += 1) {
        const ad: u64 = if (d < 0) #bit_cast(u64, -d) else #bit_cast(u64, d);
        if (ad < 2 or log2_exact(ad) != null) continue;
        for n in ns { try #expect(sdiv(n, d) == n / d); }
    }
    const big = [_]i64{ 1000000007, -1000000007, 0x7fffffffffffffff, -0x7fffffffffffffff, 0x100000001 };
    for bd in big {
        for n in ns { try #expect(sdiv(n, bd) == n / bd); }
    }
}
