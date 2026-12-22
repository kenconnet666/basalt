//*
f80 和 f128 互转 LLVM 调的两个函数（名字、参数、返回值同 compiler-rt / libgcc）：__extendxftf2、__trunctfxf2。
只在 x87 的 long double 的目标（platform.Target.x87_long_double）上、和 soft_f128_abi 一起读进来（selfhost/front/load/runtime.bsl）：
不链 C 运行时（nocrt）时没有 compiler-rt。f80 只在 x86 上有，所以文件名带 .x86：整个包一起编时（basalt test std/core）别的架构不读它。
*//

// f80（x87 的扩展精度：1 位符号、15 位指数、显式的整数位、63 位小数）和 f128 互转。两者的指数偏置一样（16383），
// 变宽是精确的：小数左移 49 位；伪次正规数（指数是 0、整数位是 1）的值是 1.m × 2^-16382，指数记 1
export fn __extendxftf2(a: f80) f128 {
    return #bit_cast(f128, x80_to_x128(#bit_cast(u80, a)));
}

// 变窄：112 位小数就近舍入到 63 位（一样近取偶），进位可能进到指数（到无穷）；NaN 留着载荷、置成安静的
export fn __trunctfxf2(a: f128) f80 {
    return #bit_cast(f80, x128_to_x80(#bit_cast(u128, a)));
}

fn x80_to_x128(b: u80) u128 {
    const sign = (b >> 79) as u128;
    var exp = ((b >> 64) & 0x7fff) as u128;
    const int_bit = (b >> 63) & 1;
    const frac = (b & 0x7fff_ffff_ffff_ffff) as u128;
    if (exp == 0 and int_bit == 1) exp = 1;
    return (sign << 127) | (exp << 112) | (frac << 49);
}

fn x128_to_x80(b: u128) u80 {
    const sign = (b >> 127) as u80;
    var exp = ((b >> 112) & 0x7fff) as u80;
    const frac = b & ((1 as u128) << 112) - 1;
    const int_bit: u80 = 1 << 63;
    if (exp == 0x7fff) { // 无穷、NaN：不舍入
        const payload = (frac >> 49) as u80;
        const quiet: u80 = if (frac != 0) 1 << 62 else 0;
        return (sign << 79) | (exp << 64) | int_bit | payload | quiet;
    }
    var sig = (if (exp != 0) int_bit else 0) | ((frac >> 49) as u80); // 64 位的有效数（带显式的整数位）
    const rem = frac & (((1 as u128) << 49) - 1);
    const half: u128 = 1 << 48;
    if (rem > half or (rem == half and (sig & 1) == 1)) {
        sig += 1;
        if (sig == (1 as u80) << 64) { // 规格化数进位溢出：有效数回到 1.0、指数加 1
            sig = int_bit;
            exp += 1;
            if (exp == 0x7fff) return (sign << 79) | (exp << 64) | int_bit; // 舍入成无穷
        } else if (exp == 0 and (sig & int_bit) != 0) {
            exp = 1; // 次正规数进位成最小的规格化数
        }
    }
    return (sign << 79) | (exp << 64) | sig;
}

test "f80 和 f128 互转：精确变宽、就近取偶变窄、进位、次正规数、无穷和 NaN" {
    const one80: u80 = 0x3fff_8000_0000_0000_0000;
    const one128: u128 = 0x3fff_0000_0000_0000_0000_0000_0000_0000;
    try #expect(x80_to_x128(one80) == one128 and x128_to_x80(one128) == one80);
    try #expect(x80_to_x128(0xbfff_c000_0000_0000_0000) == 0xbfff_8000_0000_0000_0000_0000_0000_0000); // -1.5
    try #expect(x80_to_x128(0x0000_0000_0000_0000_0001) == 0x0000_0000_0000_0000_0002_0000_0000_0000); // 最小的次正规数
    try #expect(x80_to_x128(0x0000_8000_0000_0000_0000) == 0x0001_0000_0000_0000_0000_0000_0000_0000); // 伪次正规数
    const half_ulp: u128 = 1 << 48;
    try #expect(x128_to_x80(one128 | half_ulp) == one80); // 正好一半：取偶（不进）
    try #expect(x128_to_x80(one128 | (half_ulp * 3)) == one80 + 2); // 1 + 1.5 ulp：进到偶数
    try #expect(x128_to_x80(one128 | half_ulp | 1) == one80 + 1); // 过一半：进
    try #expect(x128_to_x80(0x3fff_ffff_ffff_ffff_ffff_ffff_ffff_ffff) == 0x4000_8000_0000_0000_0000); // 进位进到指数
    try #expect(x128_to_x80(0x7ffe_ffff_ffff_ffff_ffff_ffff_ffff_ffff) == 0x7fff_8000_0000_0000_0000); // 最大值舍入成无穷
    try #expect(x128_to_x80(0x7fff_0000_0000_0000_0000_0000_0000_0000) == 0x7fff_8000_0000_0000_0000); // 无穷
    try #expect(x128_to_x80(0x7fff_0000_0000_0000_0000_0000_0000_0001) & 0x4000_0000_0000_0000 != 0); // 信号 NaN 变安静
}
