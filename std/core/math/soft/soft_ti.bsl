// 128 位整数的乘、移位的库函数（compiler-rt 的 __multi3、__muloti4、__ashlti3、__lshrti3、__ashrti3）：wasm32 上 LLVM 把这些运算换成调它们
// （i686、armv7 上就地展开），wasi 的 sysroot 不带 compiler-rt，wasi-libc 自己也调 __muloti4。selfhost/front/load/runtime.bsl 在 wasm32 上当运行时
// 的叶子读（总是生成：生成的代码、C 库都可能引用）。按两段 u64 算：这里不用 128 位的乘、移位（不然又调回自己）

const Halves = struct { lo: u64, hi: u64 };

fn split(x: i128) Halves {
    var v = x;
    const p = (&v) as [*]const u64;
    return .{ .lo = p[0], .hi = p[1] };
}

fn join(h: Halves) i128 {
    var v: i128 = 0;
    const p = (&v) as [*]u64;
    p[0] = h.lo;
    p[1] = h.hi;
    return v;
}

// a * b 的 128 位积（拆成 32 位的两半乘）
fn mul_64(a: u64, b: u64) Halves {
    const a0 = a & 0xffffffff;
    const a1 = a >> 32;
    const b0 = b & 0xffffffff;
    const b1 = b >> 32;
    // 回绕的乘加（不会真溢出）：debug 档查溢出的 * 在 wasm 上要 128 位的乘，又调回 __multi3
    const p00 = a0 *% b0;
    const p01 = a0 *% b1;
    const p10 = a1 *% b0;
    const mid = (p00 >> 32) +% (p01 & 0xffffffff) +% (p10 & 0xffffffff);
    return .{ .lo = (mid << 32) | (p00 & 0xffffffff), .hi = a1 *% b1 +% (p01 >> 32) +% (p10 >> 32) +% (mid >> 32) };
}

// 积的低 128 位（有符号、无符号一样）
export fn __multi3(a: i128, b: i128) i128 {
    const x = split(a);
    const y = split(b);
    var p = mul_64(x.lo, y.lo);
    p.hi = p.hi +% x.lo *% y.hi +% x.hi *% y.lo;
    return join(p);
}

// 有符号的乘，overflow 写进有没有溢出：两边的绝对值按无符号乘，再看积装不装得下（负的积的绝对值最大 2^127，正的最大 2^127 - 1）
export fn __muloti4(a: i128, b: i128, overflow: *i32) i128 {
    const neg_a = a < 0;
    const neg_b = b < 0;
    const x = split(if (neg_a) 0 -% a else a);
    const y = split(if (neg_b) 0 -% b else b);
    var over = x.hi != 0 and y.hi != 0;
    const low = mul_64(x.lo, y.lo);
    const c1 = mul_64(x.hi, y.lo);
    const c2 = mul_64(x.lo, y.hi);
    over = over or c1.hi != 0 or c2.hi != 0;
    const s1 = low.hi +% c1.lo;
    const s2 = s1 +% c2.lo;
    over = over or s1 < low.hi or s2 < s1;
    const top: u64 = 1 << 63;
    const neg = neg_a != neg_b;
    over = over or s2 > top or (s2 == top and (!neg or low.lo != 0));
    overflow.* = if (over) 1 else 0;
    const m = join(.{ .lo = low.lo, .hi = s2 });
    return if (neg) 0 -% m else m;
}

export fn __ashlti3(a: i128, b: i32) i128 {
    return shift(a, b, 0);
}

export fn __lshrti3(a: i128, b: i32) i128 {
    return shift(a, b, 1);
}

export fn __ashrti3(a: i128, b: i32) i128 {
    return shift(a, b, 2);
}

// kind：0 左移、1 逻辑右移、2 算术右移；移位量取模 128
fn shift(a: i128, b: i32, kind: u32) i128 {
    const n = #bit_cast(u32, b) & 127;
    if (n == 0) return a;
    const x = split(a);
    if (kind == 0) {
        if (n >= 64) return join(.{ .lo = 0, .hi = x.lo << #trunc(u6, n - 64) });
        const k = #trunc(u6, n);
        return join(.{ .lo = x.lo << k, .hi = (x.hi << k) | (x.lo >> #trunc(u6, 64 - n)) });
    }
    const fill: u64 = if (kind == 2 and x.hi >> 63 != 0) 0xffffffffffffffff else 0;
    if (n >= 64) return join(.{ .lo = shr(x.hi, n - 64, kind), .hi = fill });
    const k = #trunc(u6, n);
    return join(.{ .lo = (x.lo >> k) | (x.hi << #trunc(u6, 64 - n)), .hi = shr(x.hi, n, kind) });
}

// 64 位的右移（n 小于 64）：kind 2 是算术右移
fn shr(v: u64, n: u32, kind: u32) u64 {
    const k = #trunc(u6, n);
    return if (kind == 2) #bit_cast(u64, #bit_cast(i64, v) >> k) else v >> k;
}

test "128 位的乘、移位的库函数：和直接算的一样" {
    var o: i32 = 0;
    const big: i128 = 0x1234_5678_9abc_def0_1122_3344_5566_7788;
    try #expect(__multi3(big, 3) == big *% 3 and __multi3(-7, 6) == -42);
    try #expect(__muloti4(big, 3, &o) == big * 3 and o == 0);
    _ = __muloti4(big, big, &o);
    try #expect(o == 1);
    const min: i128 = -(1 << 126) * 2;
    try #expect(__muloti4(min, 1, &o) == min and o == 0);
    _ = __muloti4(min, -1, &o);
    try #expect(o == 1);
    try #expect(__ashlti3(big, 4) == big << 4 and __ashlti3(1, 100) == (1 as i128) << 100);
    try #expect(__lshrti3(-1, 120) == 0xff and __ashrti3(-256, 4) == -16 and __ashrti3(big, 70) == big >> 70);
}
