// 浮点写成文字（std.core.fmt）：最短的、读回来一样的写法（Ryu；值取自 Ryu 自己的测试 d2s_test.cc / f2s_test.cc），按 JavaScript 的规矩排
// （第一位在 10^-7 和 10^21 之间写小数，别的写 1e-7、1.5e+21）；f32 按 f32 的精度找；随机的位写出来再读回来一样；{v:.N} 按精确值舍入
// #test
// #output: ok   f64 的最短写法
// #output: ok   f32 的最短写法
// #output: ok   随机的位：写出来读回来一样
// #output: ok   定点小数按精确的二进制值舍入
// #output: ok   解析：最近的那个、一样近取偶数、f32 直接舍入
// #output: ok   解析 f16 / bf16 / f80 / f128：各自直接舍入；最短写法读回来一样；Infinity / NaN 不分大小写
// #output: 6 passed, 0 failed
import std.core.fmt;
import std.io;

fn f64_bits(b: u64) f64 {
    return #bit_cast(f64, b);
}

fn f32_bits(b: u32) f32 {
    return #bit_cast(f32, b);
}

fn expect_text(got: []const u8, want: []const u8) !void {
    if (got != want) io.println($"got {got}, want {want}");
    try #expect(got == want);
}

fn expect_f64(v: f64, want: []const u8) !void {
    var buf: [64]u8 = undefined;
    try expect_text(try fmt.buf_print(&buf, $"{v}"), want);
}

fn expect_f32(v: f32, want: []const u8) !void {
    var buf: [64]u8 = undefined;
    try expect_text(try fmt.buf_print(&buf, $"{v}"), want);
}

test "f64 的最短写法" {
    try expect_f64(0.0, "0");
    try expect_f64(-0.0, "-0");
    try expect_f64(1.0, "1");
    try expect_f64(-1.5, "-1.5");
    const tenth: f64 = 0.1;
    try expect_f64(tenth + 0.2, "0.30000000000000004"); // 有类型的 f64 相加（没定类型的 0.1 + 0.2 是精确的 0.3）
    try expect_f64(0.1 + 0.2, "0.3");
    try expect_f64(2.2250738585072014e-308, "2.2250738585072014e-308");
    try expect_f64(f64_bits(0x7fefffffffffffff), "1.7976931348623157e+308");
    try expect_f64(f64_bits(1), "5e-324");
    try expect_f64(2.98023223876953125e-8, "2.9802322387695312e-8");
    try expect_f64(-2.109808898695963e16, "-21098088986959630");
    try expect_f64(4.940656e-318, "4.940656e-318");
    try expect_f64(1.18575755e-316, "1.18575755e-316");
    try expect_f64(2.989102097996e-312, "2.989102097996e-312");
    try expect_f64(9.0608011534336e15, "9060801153433600");
    try expect_f64(4.708356024711512e18, "4708356024711512000");
    try expect_f64(f64_bits(0x4830F0CF064DD592), "5.764607523034235e+39");
    try expect_f64(f64_bits(0x4840F0CF064DD592), "1.152921504606847e+40");
    try expect_f64(1.234567895, "1.234567895");
    try expect_f64(4.294967295, "4.294967295");
    try expect_f64(9007199254740991.0, "9007199254740991");
    try expect_f64(9223372036854775808.0, "9223372036854776000");
    // 什么时候写小数：第一位在 10^-7 和 10^21 之间
    try expect_f64(1e20, "100000000000000000000");
    try expect_f64(1e21, "1e+21");
    try expect_f64(1.5e21, "1.5e+21");
    try expect_f64(0.000001, "0.000001");
    try expect_f64(0.00000123, "0.00000123");
    try expect_f64(1e-7, "1e-7");
    try expect_f64(1.23e-7, "1.23e-7");
    try expect_f64(123.456, "123.456");
}

test "f32 的最短写法" {
    try expect_f32(3.14, "3.14");
    try expect_f32(0.1, "0.1");
    try expect_f32(-0.0, "-0");
    try expect_f32(f32_bits(0x7f7fffff), "3.4028235e+38");
    try expect_f32(f32_bits(1), "1e-45");
    try expect_f32(1.1754944e-38, "1.1754944e-38");
    try expect_f32(3.355445e7, "33554450");
    try expect_f32(8.999999e9, "9000000000");
    try expect_f32(3.4366717e10, "34366720000");
    try expect_f32(3.0540412e5, "305404.12");
    try expect_f32(2.4414062e-4, "0.00024414062");
    try expect_f32(4.7223665e21, "4.7223665e+21");
    try expect_f32(16777216.0, "16777216");
    try expect_f32(-2.47e-43, "-2.47e-43");
    try expect_f32(5.3399997e9, "5339999700");
    try expect_f32(1.5846085e29, "1.5846086e+29");
    try expect_f32(0.007812537, "0.007812537");
}

test "随机的位：写出来读回来一样" {
    var x: u64 = 0x9e3779b97f4a7c15;
    var buf: [64]u8 = undefined;
    for _ in [0..20000) {
        x ^= x << 13; // xorshift64
        x ^= x >> 7;
        x ^= x << 17;
        const v = f64_bits(x);
        if (v != v or v - v != 0) continue; // nan、inf
        const s = try fmt.buf_print(&buf, $"{v}");
        const back = fmt.parse_float(f64, s) catch return error.invalid_number;
        if (#bit_cast(u64, back) != x) io.println($"{x:x}: {s}");
        try #expect(#bit_cast(u64, back) == x);
        const h = f32_bits(#trunc(u32, x >> 32));
        if (h != h or h - h != 0) continue;
        const t = try fmt.buf_print(&buf, $"{h}");
        try #expect(#bit_cast(u32, fmt.parse_float(f32, t) catch return error.invalid_number) == #trunc(u32, x >> 32));
    }
}

fn bits64(s: []const u8) !u64 {
    return #bit_cast(u64, fmt.parse_float(f64, s) catch return error.invalid_number);
}

fn bits32(s: []const u8) !u32 {
    return #bit_cast(u32, fmt.parse_float(f32, s) catch return error.invalid_number);
}

test "解析：最近的那个、一样近取偶数、f32 直接舍入" {
    try #expect((try bits64("0.1")) == 0x3fb999999999999a);
    try #expect((try bits64("-0")) == 0x8000000000000000);
    try #expect((try bits64("1e23")) == 0x44b52d02c7e14af6); // 超出精确乘除的范围：Eisel-Lemire
    try #expect((try bits64("9007199254740993")) == 0x4340000000000000); // 恰好在中间：取偶数
    try #expect((try bits64("9007199254740995")) == 0x4340000000000002);
    try #expect((try bits64("2.2250738585072013e-308")) == 0x0010000000000000); // 舍入完正好是最小的规格化数
    try #expect((try bits64("2.2250738585072011e-308")) == 0x000fffffffffffff);
    try #expect((try bits64("4.9406564584124654e-324")) == 1);
    try #expect((try bits64("2.4703282292062327e-324")) == 0); // 不到最小的非规格化数的一半
    try #expect((try bits64("2.4703282292062328e-324")) == 1);
    try #expect((try bits64("1.7976931348623157e308")) == 0x7fefffffffffffff);
    try #expect((try bits64("1.7976931348623159e308")) == 0x7ff0000000000000); // 过了最大值和无穷的中点
    try #expect((try bits64("1e-400")) == 0 and (try bits64("-1e999999999999")) == 0xfff0000000000000);
    try #expect((try bits64("0.1000000000000000055511151231257827021181583404541015625")) == 0x3fb999999999999a); // 很多位
    try #expect((try bits64("9007199254740993.0000000000000000001")) == 0x4340000000000001); // 第 19 位后还有非零，精确值大于中点
    try #expect((try bits64(".5")) == 0x3fe0000000000000 and (try bits64("5.")) == 0x4014000000000000 and (try bits64("+1E+2")) == 0x4059000000000000);
    try #expect((try bits32("3.14")) == 0x4048f5c3);
    try #expect((try bits32("1.0000000596046448")) == 0x3f800001); // 先到 f64 再转 f32 会二次舍入成 1.0
    try #expect((try bits32("1.00000005960464477550")) == 0x3f800001); // 和 f32 的中点直接比较
    // 1 和下一个数的中点、尾数为奇数时向上舍入、指数写法和前导零。
    try #expect((try bits32("1.000000059604644775390625")) == 0x3f800000);
    try #expect((try bits32("-0001000000178813934326171875e-24")) == 0xbf800002);
    try #expect((try bits64("1.00000000000000011102230246251565404236316680908203125")) == 0x3ff0000000000000);
    try #expect((try bits64("1.00000000000000033306690738754696212708950042724609375")) == 0x3ff0000000000002);
    // 2^-1075 两侧、f32 最大有限值与溢出的分界（2^128 - 2^103）。
    try #expect((try bits64("-2.47032822920623272088284396434110686182529e-324")) == 0x8000000000000000);
    try #expect((try bits64("+2.47032822920623272088284396434110686182530e-324")) == 1);
    try #expect((try bits32("340282356779733661637539395458142568447")) == 0x7f7fffff);
    try #expect((try bits32("340282356779733661637539395458142568448")) == 0x7f800000);
    // 一个很远的非零位也会改变恰好一半的结果。
    var long: [2048]u8 = undefined;
    const prefix = "1.000000059604644775390625";
    for i in [0..long.len) { long[i] = if (i < prefix.len) prefix[i] else '0'; }
    try #expect((try bits32(&long)) == 0x3f800000);
    long[^1] = '1';
    try #expect((try bits32(&long)) == 0x3f800001);
    try #expect((try bits32("3.4028235677973366e38")) == 0x7f7fffff and (try bits32("3.4028236e38")) == 0x7f800000);
    try #expect((try bits32("1.4e-45")) == 1 and (try bits32("7e-46")) == 0);
    try #expect_error(error.invalid_number, fmt.parse_float(f64, ""));
    try #expect_error(error.invalid_number, fmt.parse_float(f64, "."));
    try #expect_error(error.invalid_number, fmt.parse_float(f64, "1e"));
    try #expect_error(error.invalid_number, fmt.parse_float(f64, "1.2.3"));
    try #expect_error(error.invalid_number, fmt.parse_float(f64, " 1"));
}

test "解析 f16 / bf16 / f80 / f128：各自直接舍入；最短写法读回来一样；Infinity / NaN 不分大小写" {
    try #expect(#bit_cast(u16, try fmt.parse_float(f16, "65504")) == 0x7bff and #bit_cast(u16, try fmt.parse_float(f16, "-65520")) == 0xfc00);
    try #expect(#bit_cast(u16, try fmt.parse_float(bf16, "1.0078125")) == 0x3f81); // 1 + 2^-7
    try #expect(#bit_cast(u80, try fmt.parse_float(f80, "1.189731495357231765E4932")) == 0x7ffe_ffff_ffff_ffff_ffff);
    try #expect(#bit_cast(u128, try fmt.parse_float(f128, "-1")) == 0xbfff_0000_0000_0000_0000_0000_0000_0000);
    var buf: [64]u8 = undefined;
    const third: f128 = 1.0 / 3.0;
    try #expect(try fmt.parse_float(f128, try fmt.buf_print(&buf, $"{third}")) == third);
    const two_thirds: f80 = 2.0 / 3.0;
    try #expect(try fmt.parse_float(f80, try fmt.buf_print(&buf, $"{two_thirds}")) == two_thirds);
    const tenth: bf16 = 0.1;
    try #expect(try fmt.parse_float(bf16, try fmt.buf_print(&buf, $"{tenth}")) == tenth);
    try #expect(#bit_cast(u64, try fmt.parse_float(f64, "Infinity")) == 0x7ff0000000000000 and #bit_cast(u64, try fmt.parse_float(f64, "-INF")) == 0xfff0000000000000);
    const nan = try fmt.parse_float(f128, "NaN");
    try #expect(nan != nan);
    try #expect_error(error.invalid_number, fmt.parse_float(f128, "infinit"));
}

test "定点小数按精确的二进制值舍入" {
    var buf: [64]u8 = undefined;
    const a: f64 = 2.675; // 其实是 2.67499999…
    try expect_text(try fmt.buf_print(&buf, $"{a:.2}"), "2.67");
    const b: f64 = -0.5;
    try expect_text(try fmt.buf_print(&buf, $"{b:.0}|{b:+.3}|{1.5:+.1}"), "-0|-0.500|+1.5");
    const neg_zero = f64_bits(0x8000000000000000);
    try expect_text(try fmt.buf_print(&buf, $"{neg_zero:.2}|{neg_zero:+.0}|{2.5:.0}|{3.5:.0}"), "-0.00|-0|2|4");
    var large: [610]u8 = undefined;
    const max_finite = f64_bits(0x7fefffffffffffff);
    const text = try fmt.buf_print(&large, $"{max_finite:.300}");
    try #expect(text.len == large.len and text[309] == '.');
    try #expect((try bits64(text)) == 0x7fefffffffffffff);
    for digit in text[310..] { (try #expect(digit == '0')); }
    const c: f64 = 1e300;
    try expect_text(try fmt.buf_print(&buf, $"{c / c:.1} {-c * c:.2} {c * c:>6}"), "1.0 -inf    inf");
}
