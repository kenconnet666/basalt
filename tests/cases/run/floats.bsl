// 浮点写成文字（std.core.fmt）：最短的、读回来一样的写法（Ryu；值取自 Ryu 自己的测试 d2s_test.cc / f2s_test.cc），按 JavaScript 的规矩排
// （第一位在 10^-7 和 10^21 之间写小数，别的写 1e-7、1.5e+21）；f32 按 f32 的精度找；随机的位写出来再读回来一样；{v:.N} 按精确值舍入
// #test
// #output: ok   f64 的最短写法
// #output: ok   f32 的最短写法
// #output: ok   随机的位：写出来读回来一样
// #output: ok   定点小数按精确的二进制值舍入
// #output: ok   解析：最近的那个、一样近取偶数、f32 直接舍入
// #output: 5 passed, 0 failed
import std.core.fmt;
import std.io;

fn f64_bits(b: u64) f64 {
    return #bit_cast(f64, b);
}

fn f32_bits(b: u32) f32 {
    return #bit_cast(f32, b);
}

fn expect_text(got: []const u8, want: []const u8) anyerror!void {
    if (got != want) io.println($"got {got}, want {want}");
    #expect(got == want) catch |err| return err;
}

fn expect_f64(v: f64, want: []const u8) anyerror!void {
    var buf: [64]u8 = undefined;
    expect_text(fmt.buf_print(&buf, $"{v}") catch |err| return err, want) catch |err| return err;
}

fn expect_f32(v: f32, want: []const u8) anyerror!void {
    var buf: [64]u8 = undefined;
    expect_text(fmt.buf_print(&buf, $"{v}") catch |err| return err, want) catch |err| return err;
}

test "f64 的最短写法" {
    expect_f64(0.0, "0") catch |err| return err;
    expect_f64(-0.0, "-0") catch |err| return err;
    expect_f64(1.0, "1") catch |err| return err;
    expect_f64(-1.5, "-1.5") catch |err| return err;
    const tenth: f64 = 0.1;
    expect_f64(tenth + 0.2, "0.30000000000000004") catch |err| return err; // 有类型的 f64 相加（没定类型的 0.1 + 0.2 是精确的 0.3）
    expect_f64(0.1 + 0.2, "0.3") catch |err| return err;
    expect_f64(2.2250738585072014e-308, "2.2250738585072014e-308") catch |err| return err;
    expect_f64(f64_bits(0x7fefffffffffffff), "1.7976931348623157e+308") catch |err| return err;
    expect_f64(f64_bits(1), "5e-324") catch |err| return err;
    expect_f64(2.98023223876953125e-8, "2.9802322387695312e-8") catch |err| return err;
    expect_f64(-2.109808898695963e16, "-21098088986959630") catch |err| return err;
    expect_f64(4.940656e-318, "4.940656e-318") catch |err| return err;
    expect_f64(1.18575755e-316, "1.18575755e-316") catch |err| return err;
    expect_f64(2.989102097996e-312, "2.989102097996e-312") catch |err| return err;
    expect_f64(9.0608011534336e15, "9060801153433600") catch |err| return err;
    expect_f64(4.708356024711512e18, "4708356024711512000") catch |err| return err;
    expect_f64(f64_bits(0x4830F0CF064DD592), "5.764607523034235e+39") catch |err| return err;
    expect_f64(f64_bits(0x4840F0CF064DD592), "1.152921504606847e+40") catch |err| return err;
    expect_f64(1.234567895, "1.234567895") catch |err| return err;
    expect_f64(4.294967295, "4.294967295") catch |err| return err;
    expect_f64(9007199254740991.0, "9007199254740991") catch |err| return err;
    expect_f64(9223372036854775808.0, "9223372036854776000") catch |err| return err;
    // 什么时候写小数：第一位在 10^-7 和 10^21 之间
    expect_f64(1e20, "100000000000000000000") catch |err| return err;
    expect_f64(1e21, "1e+21") catch |err| return err;
    expect_f64(1.5e21, "1.5e+21") catch |err| return err;
    expect_f64(0.000001, "0.000001") catch |err| return err;
    expect_f64(0.00000123, "0.00000123") catch |err| return err;
    expect_f64(1e-7, "1e-7") catch |err| return err;
    expect_f64(1.23e-7, "1.23e-7") catch |err| return err;
    expect_f64(123.456, "123.456") catch |err| return err;
}

test "f32 的最短写法" {
    expect_f32(3.14, "3.14") catch |err| return err;
    expect_f32(0.1, "0.1") catch |err| return err;
    expect_f32(-0.0, "-0") catch |err| return err;
    expect_f32(f32_bits(0x7f7fffff), "3.4028235e+38") catch |err| return err;
    expect_f32(f32_bits(1), "1e-45") catch |err| return err;
    expect_f32(1.1754944e-38, "1.1754944e-38") catch |err| return err;
    expect_f32(3.355445e7, "33554450") catch |err| return err;
    expect_f32(8.999999e9, "9000000000") catch |err| return err;
    expect_f32(3.4366717e10, "34366720000") catch |err| return err;
    expect_f32(3.0540412e5, "305404.12") catch |err| return err;
    expect_f32(2.4414062e-4, "0.00024414062") catch |err| return err;
    expect_f32(4.7223665e21, "4.7223665e+21") catch |err| return err;
    expect_f32(16777216.0, "16777216") catch |err| return err;
    expect_f32(-2.47e-43, "-2.47e-43") catch |err| return err;
    expect_f32(5.3399997e9, "5339999700") catch |err| return err;
    expect_f32(1.5846085e29, "1.5846086e+29") catch |err| return err;
    expect_f32(0.007812537, "0.007812537") catch |err| return err;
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
        const s = fmt.buf_print(&buf, $"{v}") catch |err| return err;
        const back = fmt.parse_f64(s) catch return error.invalid_number;
        if (#bit_cast(u64, back) != x) io.println($"{x:x}: {s}");
        #expect(#bit_cast(u64, back) == x) catch |err| return err;
        const h = f32_bits(#trunc(u32, x >> 32));
        if (h != h or h - h != 0) continue;
        const t = fmt.buf_print(&buf, $"{h}") catch |err| return err;
        #expect(#bit_cast(u32, fmt.parse_f32(t) catch return error.invalid_number) == #trunc(u32, x >> 32)) catch |err| return err;
    }
}

fn bits64(s: []const u8) anyerror!u64 {
    return #bit_cast(u64, fmt.parse_f64(s) catch return error.invalid_number);
}

fn bits32(s: []const u8) anyerror!u32 {
    return #bit_cast(u32, fmt.parse_f32(s) catch return error.invalid_number);
}

test "解析：最近的那个、一样近取偶数、f32 直接舍入" {
    #expect((bits64("0.1") catch |err| return err) == 0x3fb999999999999a) catch |err| return err;
    #expect((bits64("-0") catch |err| return err) == 0x8000000000000000) catch |err| return err;
    #expect((bits64("1e23") catch |err| return err) == 0x44b52d02c7e14af6) catch |err| return err; // 超出精确乘除的范围：Eisel-Lemire
    #expect((bits64("9007199254740993") catch |err| return err) == 0x4340000000000000) catch |err| return err; // 恰好在中间：取偶数
    #expect((bits64("9007199254740995") catch |err| return err) == 0x4340000000000002) catch |err| return err;
    #expect((bits64("2.2250738585072013e-308") catch |err| return err) == 0x0010000000000000) catch |err| return err; // 舍入完正好是最小的规格化数
    #expect((bits64("2.2250738585072011e-308") catch |err| return err) == 0x000fffffffffffff) catch |err| return err;
    #expect((bits64("4.9406564584124654e-324") catch |err| return err) == 1) catch |err| return err;
    #expect((bits64("2.4703282292062327e-324") catch |err| return err) == 0) catch |err| return err; // 不到最小的非规格化数的一半
    #expect((bits64("2.4703282292062328e-324") catch |err| return err) == 1) catch |err| return err;
    #expect((bits64("1.7976931348623157e308") catch |err| return err) == 0x7fefffffffffffff) catch |err| return err;
    #expect((bits64("1.7976931348623159e308") catch |err| return err) == 0x7ff0000000000000) catch |err| return err; // 过了最大值和无穷的中点
    #expect((bits64("1e-400") catch |err| return err) == 0 and (bits64("-1e999999999999") catch |err| return err) == 0xfff0000000000000) catch |err| return err;
    #expect((bits64("0.1000000000000000055511151231257827021181583404541015625") catch |err| return err) == 0x3fb999999999999a) catch |err| return err; // 很多位
    #expect((bits64("9007199254740993.0000000000000000001") catch |err| return err) == 0x4340000000000001) catch |err| return err; // 第 19 位后还有非零，精确值大于中点
    #expect((bits64(".5") catch |err| return err) == 0x3fe0000000000000 and (bits64("5.") catch |err| return err) == 0x4014000000000000 and (bits64("+1E+2") catch |err| return err) == 0x4059000000000000) catch |err| return err;
    #expect((bits32("3.14") catch |err| return err) == 0x4048f5c3) catch |err| return err;
    #expect((bits32("1.0000000596046448") catch |err| return err) == 0x3f800001) catch |err| return err; // 先到 f64 再转 f32 会二次舍入成 1.0
    #expect((bits32("1.00000005960464477550") catch |err| return err) == 0x3f800001) catch |err| return err; // 和 f32 的中点直接比较
    // 1 和下一个数的中点、尾数为奇数时向上舍入、指数写法和前导零。
    #expect((bits32("1.000000059604644775390625") catch |err| return err) == 0x3f800000) catch |err| return err;
    #expect((bits32("-0001000000178813934326171875e-24") catch |err| return err) == 0xbf800002) catch |err| return err;
    #expect((bits64("1.00000000000000011102230246251565404236316680908203125") catch |err| return err) == 0x3ff0000000000000) catch |err| return err;
    #expect((bits64("1.00000000000000033306690738754696212708950042724609375") catch |err| return err) == 0x3ff0000000000002) catch |err| return err;
    // 2^-1075 两侧、f32 最大有限值与溢出的分界（2^128 - 2^103）。
    #expect((bits64("-2.47032822920623272088284396434110686182529e-324") catch |err| return err) == 0x8000000000000000) catch |err| return err;
    #expect((bits64("+2.47032822920623272088284396434110686182530e-324") catch |err| return err) == 1) catch |err| return err;
    #expect((bits32("340282356779733661637539395458142568447") catch |err| return err) == 0x7f7fffff) catch |err| return err;
    #expect((bits32("340282356779733661637539395458142568448") catch |err| return err) == 0x7f800000) catch |err| return err;
    // 一个很远的非零位也会改变恰好一半的结果。
    var long: [2048]u8 = undefined;
    const prefix = "1.000000059604644775390625";
    for i in [0..long.len) { long[i] = if (i < prefix.len) prefix[i] else '0'; }
    #expect((bits32(&long) catch |err| return err) == 0x3f800000) catch |err| return err;
    long[^1] = '1';
    #expect((bits32(&long) catch |err| return err) == 0x3f800001) catch |err| return err;
    #expect((bits32("3.4028235677973366e38") catch |err| return err) == 0x7f7fffff and (bits32("3.4028236e38") catch |err| return err) == 0x7f800000) catch |err| return err;
    #expect((bits32("1.4e-45") catch |err| return err) == 1 and (bits32("7e-46") catch |err| return err) == 0) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64("")) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64(".")) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64("1e")) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64("1.2.3")) catch |err| return err;
    #expect_error(error.invalid_number, fmt.parse_f64(" 1")) catch |err| return err;
}

test "定点小数按精确的二进制值舍入" {
    var buf: [64]u8 = undefined;
    const a: f64 = 2.675; // 其实是 2.67499999…
    expect_text(fmt.buf_print(&buf, $"{a:.2}") catch |err| return err, "2.67") catch |err| return err;
    const b: f64 = -0.5;
    expect_text(fmt.buf_print(&buf, $"{b:.0}|{b:+.3}|{1.5:+.1}") catch |err| return err, "-0|-0.500|+1.5") catch |err| return err;
    const neg_zero = f64_bits(0x8000000000000000);
    expect_text(fmt.buf_print(&buf, $"{neg_zero:.2}|{neg_zero:+.0}|{2.5:.0}|{3.5:.0}") catch |err| return err, "-0.00|-0|2|4") catch |err| return err;
    var large: [610]u8 = undefined;
    const max_finite = f64_bits(0x7fefffffffffffff);
    const text = fmt.buf_print(&large, $"{max_finite:.300}") catch |err| return err;
    #expect(text.len == large.len and text[309] == '.') catch |err| return err;
    #expect((bits64(text) catch |err| return err) == 0x7fefffffffffffff) catch |err| return err;
    for digit in text[310..] { (#expect(digit == '0') catch |err| return err); }
    const c: f64 = 1e300;
    expect_text(fmt.buf_print(&buf, $"{c / c:.1} {-c * c:.2} {c * c:>6}") catch |err| return err, "1.0 -inf    inf") catch |err| return err;
}
