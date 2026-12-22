// f80 和文字互转、和位模式互转（f80 只有 80 位，存的字节数 x86_64 是 16、i686 是 12：#bit_cast 按位数对）；别的浮点在 floats.bsl
// #test
// #only: x86_64, i686（f80 是 x87 的）
// #output: ok   解析 f80：直接舍入；最短写法读回来一样
// #output: ok   f80 和 u80 按位互转
// #output: 2 passed, 0 failed
import std.core.fmt;

test "解析 f80：直接舍入；最短写法读回来一样" {
    try #expect(#bit_cast(u80, try fmt.parse_float(f80, "1.189731495357231765E4932")) == 0x7ffe_ffff_ffff_ffff_ffff);
    try #expect(#bit_cast(u80, try fmt.parse_float(f80, "-Infinity")) == 0xffff_8000_0000_0000_0000);
    var buf: [64]u8 = undefined;
    const two_thirds: f80 = 2.0 / 3.0;
    try #expect(try fmt.parse_float(f80, try fmt.buf_print(&buf, $"{two_thirds}")) == two_thirds);
}

test "f80 和 u80 按位互转" {
    const bits: u80 = #black_box(0x3fff_c000_0000_0000_0001); // 1.5 加最低的一位
    const x = #bit_cast(f80, bits);
    try #expect(x > 1.5 and #bit_cast(u80, x) == bits);
    try #expect(comptime #bit_cast(u80, -2.0 as f80) == 0xc000_8000_0000_0000_0000);
}
