//*
软件的 AES：没有 AES 指令的机器用（32 位 x86、RISC-V、WebAssembly……，还有关掉了 AES-NI 的虚拟机）。
位切片（bitslice）：八块一起，每个字装的是各块各字节的同一位，S 盒是一串与、异或——不按秘密查表，用多少时间不看内容。
一块也按八块的功夫算，一块一块串着来的（CBC 加密）比并着来的慢八倍。

做法照 BearSSL 的 aes_ct64（Thomas Pornin，MIT 许可，https://www.bearssl.org/），S 盒的电路出自 Boyar、Peralta
“A new combinational logic minimization technique with applications to cryptology”；那边一次四块，这里的字是两道 64 位的向量，一次八块。

原来的许可（MIT）：

Copyright (c) 2016 Thomas Pornin <pornin@bolet.org>

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy,
modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software
is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
*//

import std.core.mem;

const W = #Vector(2, u64); // 第 0 道装第 0～3 块，第 1 道装第 4～7 块
const Keys = [15]W; // 每轮一个：压着的，用的时候展开（add_round_key）

fn all(comptime x: u64) W { return #splat(W, x); }

// S 盒：八个位面进、八个位面出
fn sub_bytes(q: *[8]W) void {
    const x0 = q[7]; const x1 = q[6]; const x2 = q[5]; const x3 = q[4];
    const x4 = q[3]; const x5 = q[2]; const x6 = q[1]; const x7 = q[0];
    // 上面的线性变换
    const y14 = x3 ^ x5; const y13 = x0 ^ x6; const y9 = x0 ^ x3; const y8 = x0 ^ x5; const t0 = x1 ^ x2;
    const y1 = t0 ^ x7; const y4 = y1 ^ x3; const y12 = y13 ^ y14; const y2 = y1 ^ x0; const y5 = y1 ^ x6;
    const y3 = y5 ^ y8; const t1 = x4 ^ y12; const y15 = t1 ^ x5; const y20 = t1 ^ x1; const y6 = y15 ^ x7;
    const y10 = y15 ^ t0; const y11 = y20 ^ y9; const y7 = x7 ^ y11; const y17 = y10 ^ y11; const y19 = y10 ^ y8;
    const y16 = t0 ^ y11; const y21 = y13 ^ y16; const y18 = x0 ^ y16;
    // 中间的非线性部分
    const t2 = y12 & y15; const t3 = y3 & y6; const t4 = t3 ^ t2; const t5 = y4 & x7; const t6 = t5 ^ t2;
    const t7 = y13 & y16; const t8 = y5 & y1; const t9 = t8 ^ t7; const t10 = y2 & y7; const t11 = t10 ^ t7;
    const t12 = y9 & y11; const t13 = y14 & y17; const t14 = t13 ^ t12; const t15 = y8 & y10; const t16 = t15 ^ t12;
    const t17 = t4 ^ t14; const t18 = t6 ^ t16; const t19 = t9 ^ t14; const t20 = t11 ^ t16; const t21 = t17 ^ y20;
    const t22 = t18 ^ y19; const t23 = t19 ^ y21; const t24 = t20 ^ y18; const t25 = t21 ^ t22;
    const t26 = t21 & t23; const t27 = t24 ^ t26; const t28 = t25 & t27; const t29 = t28 ^ t22;
    const t30 = t23 ^ t24; const t31 = t22 ^ t26; const t32 = t31 & t30; const t33 = t32 ^ t24;
    const t34 = t23 ^ t33; const t35 = t27 ^ t33; const t36 = t24 & t35; const t37 = t36 ^ t34;
    const t38 = t27 ^ t36; const t39 = t29 & t38; const t40 = t25 ^ t39; const t41 = t40 ^ t37;
    const t42 = t29 ^ t33; const t43 = t29 ^ t40; const t44 = t33 ^ t37; const t45 = t42 ^ t41;
    const z0 = t44 & y15; const z1 = t37 & y6; const z2 = t33 & x7; const z3 = t43 & y16; const z4 = t40 & y1;
    const z5 = t29 & y7; const z6 = t42 & y11; const z7 = t45 & y17; const z8 = t41 & y10; const z9 = t44 & y12;
    const z10 = t37 & y3; const z11 = t33 & y4; const z12 = t43 & y13; const z13 = t40 & y5; const z14 = t29 & y2;
    const z15 = t42 & y9; const z16 = t45 & y14; const z17 = t41 & y8;
    // 下面的线性变换
    const t46 = z15 ^ z16; const t47 = z10 ^ z11; const t48 = z5 ^ z13; const t49 = z9 ^ z10; const t50 = z2 ^ z12;
    const t51 = z2 ^ z5; const t52 = z7 ^ z8; const t53 = z0 ^ z3; const t54 = z6 ^ z7; const t55 = z16 ^ z17;
    const t56 = z12 ^ t48; const t57 = t50 ^ t53; const t58 = z4 ^ t46; const t59 = z3 ^ t54; const t60 = t46 ^ t57;
    const t61 = z14 ^ t57; const t62 = t52 ^ t58; const t63 = t49 ^ t58; const t64 = z4 ^ t59;
    const t65 = t61 ^ t62; const t66 = z1 ^ t63; const s0 = t59 ^ t63; const s6 = t56 ^ ~t62;
    const s7 = t48 ^ ~t60; const t67 = t64 ^ t65; const s3 = t53 ^ t66; const s4 = t51 ^ t66;
    const s5 = t47 ^ t65; const s1 = t64 ^ ~s3; const s2 = t55 ^ ~t67;
    q.* = .{ s7, s6, s5, s4, s3, s2, s1, s0 };
}

// 反过来的 S 盒：S 盒两头各套一个仿射变换
fn inv_sub_bytes(q: *[8]W) void {
    unmix(q);
    sub_bytes(q);
    unmix(q);
}

fn unmix(q: *[8]W) void {
    const a = ~q[0];
    const b = ~q[1];
    const c = q[2];
    const d = q[3];
    const e = q[4];
    const f = ~q[5];
    const g = ~q[6];
    const h = q[7];
    q.* = .{ c ^ f ^ h, d ^ g ^ a, e ^ h ^ b, f ^ a ^ c, g ^ b ^ d, h ^ c ^ e, a ^ d ^ f, b ^ e ^ g };
}

// 8 × 8 的位转置：一个字里挨着的八位 ⇄ 八个字里的同一位。做两遍还是原来的
fn transpose(q: *[8]W) void {
    for i in [0 as usize .. 4) { swap_bits(&q[2 * i], &q[2 * i + 1], 0x5555555555555555, 1); }
    for i in [0 as usize .. 4) { swap_bits(&q[i + i / 2 * 2], &q[i + i / 2 * 2 + 2], 0x3333333333333333, 2); }
    for i in [0 as usize .. 4) { swap_bits(&q[i], &q[i + 4], 0x0f0f0f0f0f0f0f0f, 4); }
}

fn swap_bits(x: *W, y: *W, comptime low: u64, comptime n: u32) void {
    const a = x.*;
    const b = y.*;
    x.* = a & all(low) | (b & all(low)) << n;
    y.* = (a & all(~low)) >> n | b & all(~low);
}

// 八块 → 位面：一块的四个字（小端）摊开，间着放进 q[i]、q[i + 4]
fn slice_in(blocks: *const [8]W) [8]W {
    var q: [8]W = undefined;
    for i in [0 as usize .. 4) {
        const a = mem.le(blocks[i]);
        const b = mem.le(blocks[i + 4]);
        const lo = #shuffle(a, b, .{ 0, 2 });
        const hi = #shuffle(a, b, .{ 1, 3 });
        q[i] = spread(lo & all(0xffffffff)) | spread(hi & all(0xffffffff)) << 8;
        q[i + 4] = spread(lo >> 32) | spread(hi >> 32) << 8;
    }
    transpose(&q);
    return q;
}

fn slice_out(blocks: *[8]W, sliced: *const [8]W) void {
    var q = sliced.*;
    transpose(&q);
    for i in [0 as usize .. 4) {
        const lo = gather(q[i]) | gather(q[i + 4]) << 32;
        const hi = gather(q[i] >> 8) | gather(q[i + 4] >> 8) << 32;
        blocks[i] = mem.le(#shuffle(lo, hi, .{ 0, 2 }));
        blocks[i + 4] = mem.le(#shuffle(lo, hi, .{ 1, 3 }));
    }
}

// 32 位摊成 64 位，每个字节后面空一个字节；gather 收回来
fn spread(x: W) W {
    const y = (x | x << 16) & all(0x0000ffff0000ffff);
    return (y | y << 8) & all(0x00ff00ff00ff00ff);
}

fn gather(x: W) W {
    const y = x & all(0x00ff00ff00ff00ff);
    const z = (y | y >> 8) & all(0x0000ffff0000ffff);
    return (z | z >> 16) & all(0xffffffff);
}

// 一轮的密钥压成两个字：四块的密钥一样，只留一份，用的时候每一位抄成四位
fn add_round_key(q: *[8]W, k: W) void {
    for i in comptime [0 as u32 .. 4) {
        const x = k >> i & all(0x1111111111111111);
        const four = (x << 4) -% x; // 最高那格绕回来
        q[i] ^= #shuffle(four, .{ 0, 0 });
        q[i + 4] ^= #shuffle(four, .{ 1, 1 });
    }
}

fn shift_rows(q: *[8]W) void {
    for *x in q {
        const v = x.*;
        x.* = v & all(0x000000000000ffff)
            | (v & all(0x00000000fff00000)) >> 4 | (v & all(0x00000000000f0000)) << 12
            | (v & all(0x0000ff0000000000)) >> 8 | (v & all(0x000000ff00000000)) << 8
            | (v & all(0xf000000000000000)) >> 12 | (v & all(0x0fff000000000000)) << 4;
    }
}

fn inv_shift_rows(q: *[8]W) void {
    for *x in q {
        const v = x.*;
        x.* = v & all(0x000000000000ffff)
            | (v & all(0x000000000fff0000)) << 4 | (v & all(0x00000000f0000000)) >> 12
            | (v & all(0x000000ff00000000)) << 8 | (v & all(0x0000ff0000000000)) >> 8
            | (v & all(0x000f000000000000)) << 12 | (v & all(0xfff0000000000000)) >> 4;
    }
}

fn turned(q: *const [8]W, comptime n: u32) [8]W {
    var r: [8]W = undefined;
    for x, *y in q, &r { y.* = x >> n | x << (64 - n); }
    return r;
}

fn half(x: W) W { return x << 32 | x >> 32; }

fn mix_columns(q: *[8]W) void {
    const r = turned(q, 16);
    const top = q[7] ^ r[7];
    var out: [8]W = undefined;
    for i in comptime [0 as usize .. 8) {
        const before = if (i == 0) top
            else if (i == 1 or i == 3 or i == 4) q[i - 1] ^ r[i - 1] ^ top
            else q[i - 1] ^ r[i - 1];
        out[i] = before ^ r[i] ^ half(q[i] ^ r[i]);
    }
    q.* = out;
}

// 反过来的列混合 = 先乘上 {04}x² + {05}，再做正着的列混合
fn inv_mix_columns(q: *[8]W) void {
    // x ^= {04}·(x ^ 隔两行的 x)
    var d: [8]W = undefined;
    for x, *y in q, &d { y.* = x ^ half(x); }
    // 乘 {04}：乘两次 {02}
    const e = .{ d[6], d[6] ^ d[7], d[0] ^ d[7], d[1] ^ d[6], d[2] ^ d[6] ^ d[7], d[3] ^ d[7], d[4], d[5] };
    for i in comptime [0 as usize .. 8) { q[i] ^= e[i]; }
    mix_columns(q);
}

/// 加密八块
pub fn soft_encrypt8(rk: *const Keys, rounds: u32, blocks: *[8]W) void {
    var q = slice_in(blocks);
    add_round_key(&q, rk[0]);
    for i in [1..rounds) {
        sub_bytes(&q);
        shift_rows(&q);
        mix_columns(&q);
        add_round_key(&q, rk[i]);
    }
    sub_bytes(&q);
    shift_rows(&q);
    add_round_key(&q, rk[rounds]);
    slice_out(blocks, &q);
}

/// 解密八块（rk 和加密用的是同一份）
pub fn soft_decrypt8(rk: *const Keys, rounds: u32, blocks: *[8]W) void {
    var q = slice_in(blocks);
    add_round_key(&q, rk[rounds]);
    var i = rounds - 1;
    while (i > 0) : (i -= 1) {
        inv_shift_rows(&q);
        inv_sub_bytes(&q);
        add_round_key(&q, rk[i]);
        inv_mix_columns(&q);
    }
    inv_shift_rows(&q);
    inv_sub_bytes(&q);
    add_round_key(&q, rk[0]);
    slice_out(blocks, &q);
}

/// 16、24、32 字节的密钥 → 每轮的（10 轮 11 个、12 轮 13 个、14 轮 15 个），照标准的样子：走硬件的也能用
pub fn plain_schedule(key: []const u8) Keys {
    const nk = key.len / 4;
    const total = 4 * (nk + 7);
    var w: [60]u32 = undefined;
    for i in [0..nk) { w[i] = mem.read(u32, key[4 * i ..][0..4], .little); }
    var rcon: u32 = 1;
    for i in [nk..total) {
        var t = w[i - 1];
        if (i % nk == 0) {
            t = sub_word(#rotr(t, 8)) ^ rcon;
            rcon = rcon << 1 ^ (rcon >> 7) * 0x11b;
        } else if (nk == 8 and i % nk == 4) t = sub_word(t);
        w[i] = w[i - nk] ^ t;
    }
    var rk = #zero(Keys);
    for *k, i in rk[0 .. total / 4], [0..) {
        const at = w[4 * i ..][0..4];
        k.* = mem.le(W{ at[0] as u64 | at[1] as u64 << 32, at[2] as u64 | at[3] as u64 << 32 });
    }
    return rk;
}

/// 同上，压成位面：soft_encrypt8、soft_decrypt8 要的
pub fn soft_schedule(key: []const u8) Keys {
    var rk = plain_schedule(key);
    for *k in &rk {
        const q = slice_in(&#splat([8]W, k.*));
        k.* = #zero(W);
        for j in [0 as u32 .. 4) { k.* |= #shuffle(q[j], q[j + 4], .{ 0, 2 }) & all(0x1111111111111111) << j; }
    }
    return rk;
}

fn sub_word(x: u32) u32 {
    var q = #zero([8]W);
    q[0] = W{ x as u64, 0 };
    transpose(&q);
    sub_bytes(&q);
    transpose(&q);
    return #trunc(u32, q[0][0]);
}

/// 64 × 64 的无进位乘（GHASH 用）：没有 pclmulqdq 的。整数乘法每隔四位放一位，进位落在空着的位上（BearSSL 的 ghash_ctmul64）
pub fn soft_clmul(a: u64, b: u64) u128 {
    const high = half_clmul(#bit_reverse(a), #bit_reverse(b));
    return half_clmul(a, b) as u128 | (#bit_reverse(high) >> 1) as u128 << 64;
}

fn half_clmul(a: u64, b: u64) u64 {
    const every: u64 = 0x1111111111111111;
    var out: u64 = 0;
    for i in comptime [0 as u32 .. 4) {
        var z: u64 = 0;
        for j in comptime [0 as u32 .. 4) { z ^= (a & every << j) *% (b & every << ((i + 4 - j) % 4)); }
        out |= z & every << i;
    }
    return out;
}
